local state, leases = KEYS[1], KEYS[2]
local t = redis.call('TIME')
local now = tonumber(t[1]) * 1000 + math.floor(tonumber(t[2]) / 1000)
local token, reported = ARGV[1], tonumber(ARGV[2])
local kind, cooldown = ARGV[3], tonumber(ARGV[4])
local seq, probe_ms = tonumber(ARGV[5]), tonumber(ARGV[6])
redis.call('ZREM', leases, token)
redis.call('ZREMRANGEBYSCORE', leases, '-inf', now)
local settled = tonumber(redis.call('HGET', state, 'settled_seq') or '0')
local issued = tonumber(redis.call('HGET', state, 'seq') or '0')
-- Fresh: no other lease settled since this one was reserved, so every credit spent
-- after the upstream observation is still an active lease. Only a fresh balance may
-- raise the ledger (top-up, or initial_credits set too low); a possibly stale one
-- can only lower it.
local fresh = seq > settled and seq <= issued
if reported >= 0 and redis.call('HEXISTS', state, 'remaining') == 1 then
    -- Expired/missing state is never recreated from a potentially stale response.
    local observed = math.max(0, reported - redis.call('ZCARD', leases))
    if not fresh then
        observed = math.min(tonumber(redis.call('HGET', state, 'remaining')), observed)
    end
    redis.call('HSET', state, 'remaining', observed,
        'reported_remaining', reported, 'observed_at', now)
end
if kind ~= '' then
    local blocked = tonumber(redis.call('HGET', state, 'blocked_until') or '0')
    redis.call('HSET', state, 'last_error', kind,
        'blocked_until', math.max(blocked, now + cooldown))
    if kind == 'exhausted' then
        redis.call('HSET', state, 'remaining', 0)
        if probe_ms > 0 then redis.call('HSET', state, 'probe_after', now + probe_ms) end
    end
end
redis.call('HSET', state, 'settled_seq', math.max(settled, issued))
-- No refund on error/cancellation and no TTL on the balance ledger.
return 1
