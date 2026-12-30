import { describe, expect, it } from 'vitest';

import { browserLabel, senderLabel } from './sender-label';

const names = new Map([['u1', 'Vinny (25406)']]);

describe('senderLabel', () => {
  it('names the login that sent it from Kuanli', () => {
    expect(
      senderLabel({ sender_type: 'agent', sender_id: 'u1', sent_via: 'kuanli' }, names)
    ).toBe('Vinny (25406)');
  });
  it('says when it was typed on the phone', () => {
    expect(senderLabel({ sender_type: 'agent', sent_via: 'phone' }, names)).toBe(
      'Sent from phone'
    );
  });
  it('does not guess for a login that is gone, or for older messages', () => {
    expect(
      senderLabel({ sender_type: 'agent', sender_id: 'u9', sent_via: 'kuanli' }, names)
    ).toBe('Removed login');
    expect(senderLabel({ sender_type: 'agent' }, names)).toBeNull();
  });
  it('says nothing on the student’s and the bot’s messages', () => {
    expect(senderLabel({ sender_type: 'customer' }, names)).toBeNull();
    expect(senderLabel({ sender_type: 'bot' }, names)).toBeNull();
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
