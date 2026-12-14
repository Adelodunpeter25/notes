import type { SignupPayload } from '@custom-types/index';

const EMAIL_PATTERN = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const MIN_PASSWORD_LENGTH = 8;
// bcrypt reads only the first 72 bytes of a password; a longer one would be
// accepted and then match on a prefix, so it is rejected instead.
const MAX_PASSWORD_BYTES = 72;
const MAX_NAME_LENGTH = 64;

/** Returns the first problem with a signup payload, or null when it is valid. Login is not checked, so existing accounts keep working. */
export function validateSignup(payload: Partial<SignupPayload>): string | null {
  const email = typeof payload.email === 'string' ? payload.email.trim() : '';
  if (!EMAIL_PATTERN.test(email) || email.length > 254) {
    return 'Enter a valid email address';
  }

  const password = typeof payload.password === 'string' ? payload.password : '';
  if (password.length < MIN_PASSWORD_LENGTH) {
    return `Password must be at least ${MIN_PASSWORD_LENGTH} characters`;
  }
  if (new TextEncoder().encode(password).length > MAX_PASSWORD_BYTES) {
    return `Password must be at most ${MAX_PASSWORD_BYTES} bytes`;
  }

  if (payload.name !== undefined && (typeof payload.name !== 'string' || payload.name.length > MAX_NAME_LENGTH)) {
    return `Name must be at most ${MAX_NAME_LENGTH} characters`;
  }
  return null;
}
