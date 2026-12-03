"""Requires a dedicated Redis; these tests execute the production Lua scripts."""

import asyncio

from netools.ip_info.client import IpregistryError
from tests.support import registry_key


async def test_atomic_budget_across_instances_and_stale_responses(registry_factory, redis):
    key = registry_key(max_concurrency=1024).model_copy(update={"initial_credits": 100})
    first, second = registry_factory(keys=[key]), registry_factory(keys=[key])
    reservations = await asyncio.gather(
        *[(first.pool if i % 2 else second.pool).try_reserve(key) for i in range(300)]
    )
    accepted = [lease for status, lease in reservations if status == "ok"]
    assert len(accepted) == 100
    assert await redis.hget(accepted[0].state, "remaining") == "0"
    await asyncio.gather(*[first.pool.finish(lease, remaining=1000) for lease in accepted])
    # The first report is fresh (1000 minus 99 leases still active); the other 99 were
    # reserved before it settled, so they may be stale and cannot raise the ledger.
    assert await redis.hget(accepted[0].state, "remaining") == "901"
    assert await redis.zcard(accepted[0].leases) == 0
    assert await redis.ttl(accepted[0].state) == -1


async def test_shared_concurrency_and_expired_lease_no_refund(registry_factory, redis):
    key = registry_key(max_concurrency=3)
    first, second = registry_factory(keys=[key]), registry_factory(keys=[key])
    reservations = await asyncio.gather(
        *[(first.pool if i % 2 else second.pool).try_reserve(key) for i in range(80)]
    )
    accepted = [lease for status, lease in reservations if status == "ok"]
    assert len(accepted) == 3
    assert {status for status, _ in reservations} == {"ok", "busy"}
    await redis.zadd(accepted[0].leases, {accepted[0].token: 1})
    assert (await second.pool.try_reserve(key))[0] == "ok"
    assert await redis.hget(accepted[0].state, "remaining") == "996"
    await first.pool.finish(accepted[0])
    assert await redis.zcard(accepted[0].leases) == 3


async def test_shared_rate_limit_and_fractional_rate(registry_factory):
    key = registry_key().model_copy(update={"requests_per_second": 2})
    first, second = registry_factory(keys=[key]), registry_factory(keys=[key])
    results = await asyncio.gather(
        *[(first.pool if i % 2 else second.pool).try_reserve(key) for i in range(30)]
    )
    assert sum(status == "ok" for status, _ in results) == 2
    slow = registry_key("slow").model_copy(update={"requests_per_second": 0.1})
    pool = registry_factory(keys=[slow]).pool
    status, lease = await pool.try_reserve(slow)
    assert status == "ok"
    await pool.finish(lease)
    assert (await pool.try_reserve(slow))[0] == "busy"


async def test_rotation_and_config_increase_keep_ledger(registry_factory, redis):
    key = registry_key()
    first = registry_factory(keys=[key])
    _, lease = await first.pool.try_reserve(key)
    await first.pool.finish(lease, remaining=10)
    rotated = key.model_copy(update={"id": "new-alias", "initial_credits": 10000})
    second = registry_factory(keys=[rotated])
    assert first.pool.state_keys(key) == second.pool.state_keys(rotated)
    status, current = await second.pool.try_reserve(rotated)
    assert status == "ok"
    assert await redis.hget(current.state, "remaining") == "9"
    # Only an upstream report reveals a top-up; this one is fresh.
    await second.pool.finish(current, remaining=20000)
    assert await redis.hget(current.state, "remaining") == "20000"


async def test_out_of_order_success_retains_newer_cooldown(registry_factory, redis):
    h = registry_factory()
    _, older = await h.pool.try_reserve(h.keys[0])
    _, newer = await h.pool.try_reserve(h.keys[0])
    await h.pool.finish(newer, error=IpregistryError("rate_limited", 120))
    blocked = await redis.hget(older.state, "blocked_until")
    await h.pool.finish(older, remaining=999)
    assert await redis.hget(older.state, "remaining") == "998"
    assert await redis.hget(older.state, "blocked_until") == blocked
    assert (await h.pool.try_reserve(h.keys[0]))[0] == "cooldown"


async def test_only_fresh_reports_raise_ledger(registry_factory, redis):
    h = registry_factory()
    key = h.keys[0]
    _, older = await h.pool.try_reserve(key)
    _, newer = await h.pool.try_reserve(key)
    await h.pool.finish(newer, remaining=500)
    # Fresh: nothing settled since it was reserved; the older lease is still active.
    assert await redis.hget(newer.state, "remaining") == "499"
    # The older response may have been observed before `newer` spent its credit.
    await h.pool.finish(older, remaining=900)
    assert await redis.hget(older.state, "remaining") == "499"
    await h.pool.finish(older, remaining=10)
    assert await redis.hget(older.state, "remaining") == "10"
    _, current = await h.pool.try_reserve(key)
    await h.pool.finish(current, remaining=800)
    assert await redis.hget(current.state, "remaining") == "800"


async def test_resync_under_concurrency_never_exceeds_reports(registry_factory, redis):
    key = registry_key(max_concurrency=64)
    first, second = registry_factory(keys=[key]), registry_factory(keys=[key])
    pools = [first.pool, second.pool]
    reservations = await asyncio.gather(*[pools[i % 2].try_reserve(key) for i in range(64)])
    leases = [lease for status, lease in reservations if status == "ok"]
    assert len(leases) == 64
    assert len({lease.seq for lease in leases}) == 64
    # Upstream spends credits in reservation order; responses settle in reverse.
    await asyncio.gather(
        *[pools[i % 2].finish(lease, remaining=50000 - lease.seq) for i, lease in enumerate(leases)]
    )
    remaining = int(await redis.hget(leases[0].state, "remaining"))
    assert 1000 < remaining <= 50000 - 64
    assert await redis.zcard(leases[0].leases) == 0


async def test_exhausted_ledger_admits_one_probe_per_interval(registry_factory, redis, settings):
    key = registry_key(max_concurrency=64).model_copy(update={"initial_credits": 6})
    config = settings.model_copy(
        update={"ipregistry_quota_safety_margin": 5, "ipregistry_exhausted_probe_seconds": 60}
    )
    first, second = (
        registry_factory(keys=[key], config=config),
        registry_factory(keys=[key], config=config),
    )
    status, lease = await first.pool.try_reserve(key)
    assert status == "ok"
    await first.pool.finish(lease)
    # Entering exhaustion schedules the first probe one interval later.
    assert (await first.pool.try_reserve(key))[0] == "exhausted"
    probe_after = int(await redis.hget(lease.state, "probe_after"))
    assert (await second.pool.try_reserve(key))[0] == "exhausted"
    assert int(await redis.hget(lease.state, "probe_after")) == probe_after
    await redis.hset(lease.state, "probe_after", 1)
    results = await asyncio.gather(
        *[(first.pool if i % 2 else second.pool).try_reserve(key) for i in range(50)]
    )
    probes = [lease for status, lease in results if status == "ok"]
    assert len(probes) == 1
    assert {status for status, _ in results} == {"ok", "exhausted"}
    assert await redis.hget(lease.state, "remaining") == "4"
    assert int(await redis.hget(lease.state, "probe_after")) > probe_after
    # A topped-up account answers the probe and reopens the pool.
    await first.pool.finish(probes[0], remaining=19000)
    assert await redis.hget(lease.state, "remaining") == "19000"
    status, after = await second.pool.try_reserve(key)
    assert status == "ok"
    assert not await redis.hexists(after.state, "probe_after")


async def test_exhaustion_defers_probe_and_zero_disables(registry_factory, redis, settings):
    config = settings.model_copy(update={"ipregistry_exhausted_probe_seconds": 60})
    h = registry_factory(config=config)
    _, lease = await h.pool.try_reserve(h.keys[0])
    await h.pool.finish(lease, error=IpregistryError("exhausted", 0))
    assert await redis.hget(lease.state, "remaining") == "0"
    assert int(await redis.hget(lease.state, "probe_after")) > int(
        await redis.hget(lease.state, "observed_at") or 0
    )
    assert (await h.pool.try_reserve(h.keys[0]))[0] == "exhausted"

    disabled = settings.model_copy(update={"ipregistry_exhausted_probe_seconds": 0})
    key = registry_key("off").model_copy(update={"initial_credits": 0})
    off = registry_factory(keys=[key], config=disabled)
    assert (await off.pool.try_reserve(key))[0] == "exhausted"
    state, _ = off.pool.state_keys(key)
    await redis.hset(state, "probe_after", 1)
    assert (await off.pool.try_reserve(key))[0] == "exhausted"
