import type { Coordinates, ExperienceId } from "@solo-compass/core";

export interface Session {
  location?: Coordinates;
  fromOldCity?: boolean;
  lastRankedIds?: ExperienceId[];
  pending?: symbol;
}

const sessions = new Map<number, Session>();

export function getSession(userId: number): Session {
  const session = sessions.get(userId) ?? {};
  sessions.set(userId, session);
  return session;
}

export function resetSession(userId: number): void {
  sessions.delete(userId);
}

export function isPending(userId: number, pending: symbol): boolean {
  return sessions.get(userId)?.pending === pending;
}
