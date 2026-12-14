import { describe, test, expect } from 'bun:test';
import { validateSignup } from '@services/validation';

describe('validateSignup', () => {
  test('accepts a normal signup', () => {
    expect(validateSignup({ email: 'a@example.com', password: 'correct horse', name: 'Ada' })).toBeNull();
  });

  test('rejects a malformed email', () => {
    expect(validateSignup({ email: 'not-an-email', password: 'longenough' })).toMatch(/email/);
    expect(validateSignup({ email: '', password: 'longenough' })).toMatch(/email/);
  });

  test('rejects a password under 8 characters', () => {
    expect(validateSignup({ email: 'a@example.com', password: 'short' })).toMatch(/at least 8/);
  });

  test('rejects a password over bcrypt’s 72-byte limit', () => {
    expect(validateSignup({ email: 'a@example.com', password: 'a'.repeat(73) })).toMatch(/72 bytes/);
    expect(validateSignup({ email: 'a@example.com', password: 'a'.repeat(72) })).toBeNull();
  });

  test('counts bytes, not characters, for the bcrypt limit', () => {
    // 30 two-byte characters = 60 bytes; 40 = 80 bytes.
    expect(validateSignup({ email: 'a@example.com', password: 'é'.repeat(40) })).toMatch(/72 bytes/);
  });

  test('rejects a name over 64 characters', () => {
    expect(validateSignup({ email: 'a@example.com', password: 'longenough', name: 'x'.repeat(65) })).toMatch(/Name/);
  });
});
