import { findEventById, listSeatsForEvent as listSeatsForEventQuery } from "../infrastructure/catalog.repository.js";
import { cacheSeats, getCachedSeats } from "../../../infrastructure/cache/seat-availability.cache.js";
import { EventNotFoundError } from "../domain/catalog.errors.js";

export interface ListSeatsForEventInput {
  eventId: number;
  status?: "available" | "held" | "booked" | undefined;
  limit?: number | undefined;
}

export async function listSeatsForEvent({ eventId, status, limit }: ListSeatsForEventInput) {
  // Only bounded queries are cached (the frontend always sends a limit, max
  // 1000): an unbounded listing of a ~400k-seat event is far too large to be
  // worth holding in Redis, so it always reads Postgres.
  const variant = limit ? `${status ?? "all"}:${limit}` : null;
  if (variant) {
    const cached = await getCachedSeats(eventId, variant);
    if (cached) return cached;
  }

  const event = await findEventById(eventId);
  if (!event) {
    throw new EventNotFoundError(eventId);
  }

  const seatRows = await listSeatsForEventQuery(eventId, status, limit);
  if (variant) await cacheSeats(eventId, variant, seatRows);
  return seatRows;
}
