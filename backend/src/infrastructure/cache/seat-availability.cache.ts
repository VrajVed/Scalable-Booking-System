import { redisConnection } from "../../config/redis.js";

// Read-through cache for an event's seat map. One Redis hash per event; each
// field is one query shape (status filter + limit) so the CDC consumer can
// invalidate every cached shape for an event with a single DEL of the key --
// no SCAN, no key pattern bookkeeping.
//
// Freshness comes from CDC, not from expiry: any write to `seats` reaches
// cdc-consumer.ts within ~1s and DELs the key. The TTL is only a backstop for
// the one window CDC can't close -- a request that read Postgres just before
// a change and writes its (now stale) result just after that change's DEL.
const BACKSTOP_TTL_SECONDS = 60;

// Bounded so a Redis outage degrades to "read Postgres directly" instead of
// hanging the seat map (the shared ioredis client retries forever).
const REDIS_TIMEOUT_MS = 200;

export function seatAvailabilityCacheKey(eventId: number | string): string {
  return `seats:availability:event:${eventId}`;
}

function withTimeout<T>(op: Promise<T>): Promise<T | null> {
  return Promise.race([
    op,
    new Promise<null>((resolve) => setTimeout(resolve, REDIS_TIMEOUT_MS, null).unref()),
  ]).catch(() => null);
}

export async function getCachedSeats(eventId: number, variant: string): Promise<unknown[] | null> {
  const raw = await withTimeout(redisConnection.hget(seatAvailabilityCacheKey(eventId), variant));
  return raw ? (JSON.parse(raw) as unknown[]) : null;
}

export async function cacheSeats(eventId: number, variant: string, seatRows: unknown[]): Promise<void> {
  const key = seatAvailabilityCacheKey(eventId);
  await withTimeout(
    redisConnection.multi().hset(key, variant, JSON.stringify(seatRows)).expire(key, BACKSTOP_TTL_SECONDS).exec(),
  );
}
