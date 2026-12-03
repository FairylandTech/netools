-- Persistent account budget: no calendar reset for prepaid/subscription balances.
local state, leases = KEYS[1], KEYS[2]
local t = redis.call('TIME')
local now = tonumber(t[1]) * 1000 + math.floor(tonumber(t[2]) / 1000)
local token, lease_ms = ARGV[1], tonumber(ARGV[2])
local concurrency, rps = tonumber(ARGV[3]), tonumber(ARGV[4])
local margin, initial = tonumber(ARGV[5]), tonumber(ARGV[6])
local probe_ms = tonumber(ARGV[7])
redis.call('ZREMRANGEBYSCORE', leases, '-inf', now)
local remaining = redis.call('HGET', state, 'remaining')
if not remaining then
    remaining = initial
    redis.call('HSET', state, 'remaining', initial)
end
remaining = tonumber(remaining)
if tonumber(redis.call('HGET', state, 'blocked_until') or '0') > now then
    return 'cooldown'
end
-- An exhausted ledger admits one real request per probe interval: ipregistry has no
-- free quota check, and only an upstream response can reveal a top-up.
local probe = false
if remaining <= margin then
    if probe_ms <= 0 then return 'exhausted' end
    local probe_after = redis.call('HGET', state, 'probe_after')
    if not probe_after then
        redis.call('HSET', state, 'probe_after', now + probe_ms)
        return 'exhausted'
    end
    if tonumber(probe_after) > now then return 'exhausted' end
    probe = true
end
if redis.call('ZCARD', leases) >= concurrency then return 'busy' end
local capacity = math.max(1, rps)
local last = tonumber(redis.call('HGET', state, 'token_at') or now)
local tokens = tonumber(redis.call('HGET', state, 'tokens') or tostring(capacity))
tokens = math.min(capacity, tokens + math.max(0, now - last) * rps / 1000)
if tokens < 1 then return 'busy' end
redis.call('HSET', state, 'tokens', tokens - 1, 'token_at', now)
if probe then
    redis.call('HSET', state, 'probe_after', now + probe_ms, 'remaining', math.max(0, remaining - 1))
else
    redis.call('HDEL', state, 'probe_after')
    redis.call('HINCRBY', state, 'remaining', -1)
end
-- Reservation order lets finish.lua tell a fresh upstream balance from a stale one.
local seq = redis.call('HINCRBY', state, 'seq', 1)
redis.call('ZADD', leases, now + lease_ms, token)
redis.call('PEXPIRE', leases, lease_ms * 2)
return {'ok', seq}
