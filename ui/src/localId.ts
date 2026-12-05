import { nanoid } from "nanoid";

// Ids for messages the client has created but the server has not acknowledged.
//
// These need to be unique among one conversation's queued messages and stable
// across a retry of the same send -- the server treats a repeated
// `client_message_id` as a retry rather than a second message, which is what
// stops a resend running the same turn twice.
//
// `crypto.randomUUID` is deliberately not used: it exists only in a secure
// context, so it is undefined when Pilot is opened over plain HTTP on a LAN
// hostname rather than on localhost, and reaching for it there threw before any
// message could be sent. `nanoid` builds on `getRandomValues`, which carries no
// such restriction, so this needs no fallback path.
export function localId(): string {
  return `local_${nanoid()}`;
}
