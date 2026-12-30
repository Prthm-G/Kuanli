import { describe, expect, it } from 'vitest';

import { browserLabel, senderLabel } from './sender-label';

describe('senderLabel', () => {
  it('shows the name with the username, so a changed name cannot pass for someone else', () => {
    expect(
      senderLabel({ sender_type: 'agent', sent_via: 'kuanli', sender_name: 'Pratham Goel', sender_login: 'vinny' })
    ).toBe('Pratham Goel @vinny');
  });
  it('says when it was typed on the phone', () => {
    expect(senderLabel({ sender_type: 'agent', sent_via: 'phone' })).toBe('Sent from phone');
  });
  it('does not guess for messages from before it was recorded', () => {
    expect(senderLabel({ sender_type: 'agent' })).toBeNull();
  });
  it('says nothing on the student’s and the bot’s messages', () => {
    expect(senderLabel({ sender_type: 'customer' })).toBeNull();
    expect(senderLabel({ sender_type: 'bot' })).toBeNull();
  });
});

describe('browserLabel', () => {
  it.each([
    ['Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/160.0.0.0 Safari/537.36', 'Chrome 160 on Windows'],
    ['Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/160.0.0.0 Safari/537.36 Edg/160.0.0.0', 'Edge 160 on Windows'],
    ['Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/160.0.0.0 Mobile Safari/537.36', 'Chrome 160 on Android'],
    ['Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1', 'Safari 26 on iPhone or iPad'],
    ['curl/8', null],
    [null, null],
  ])('%s', (ua, label) => {
    expect(browserLabel(ua)).toBe(label);
  });
});
