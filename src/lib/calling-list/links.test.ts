import { describe, expect, it } from 'vitest';

import { telHref, waHref } from './links';

describe('telHref', () => {
  it('builds a tel: link with the country code', () => {
    expect(telHref('919999900011')).toBe('tel:+919999900011');
  });
  it('adds +91 to a 10-digit number', () => {
    expect(telHref('9999900011')).toBe('tel:+919999900011');
  });
  it('strips spaces, dashes and a leading plus', () => {
    expect(telHref('+91 99999-00011')).toBe('tel:+919999900011');
    expect(telHref(' 99999 00011 ')).toBe('tel:+919999900011');
  });
  it('null for empty or non-numeric input', () => {
    expect(telHref('')).toBeNull();
    expect(telHref(null)).toBeNull();
    expect(telHref(undefined)).toBeNull();
    expect(telHref('no phone')).toBeNull();
    expect(telHref('javascript:alert(1)')).toBeNull();
    expect(telHref('99999x00011')).toBeNull();
    expect(telHref('12345')).toBeNull();
    expect(telHref('1234567890123456')).toBeNull();
  });
});

describe('waHref', () => {
  it('builds a wa.me link from digits only', () => {
    expect(waHref('919999900011')).toBe('https://wa.me/919999900011');
  });
  it('adds 91 to a 10-digit number', () => {
    expect(waHref('9999900011')).toBe('https://wa.me/919999900011');
  });
  it('strips spaces, dashes and a leading plus', () => {
    expect(waHref('+91 99999-00011')).toBe('https://wa.me/919999900011');
  });
  it('null for empty or non-numeric input', () => {
    expect(waHref('')).toBeNull();
    expect(waHref(null)).toBeNull();
    expect(waHref('no phone')).toBeNull();
    expect(waHref('javascript:alert(1)')).toBeNull();
    expect(waHref('99999x00011')).toBeNull();
  });
});
