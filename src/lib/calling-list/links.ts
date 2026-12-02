/**
 * KB-CALLLIST: Call and WhatsApp links for a row of a calling list. The
 * buttons hand the number to the phone's dialler and to WhatsApp.
 */

/**
 * Digits with the country code, or null when the stored phone is not a plain
 * number. Spaces, dashes and one leading plus are allowed; anything else
 * (letters, a URL scheme) is refused rather than cleaned. A 10-digit number is
 * read as an Indian mobile.
 */
function dialDigits(phone: string | null | undefined): string | null {
  const cleaned = (phone ?? '').replace(/[\s-]/g, '').replace(/^\+/, '');
  if (!/^\d{8,15}$/.test(cleaned)) return null;
  return cleaned.length === 10 ? `91${cleaned}` : cleaned;
}

/** `tel:+919999900011`, or null when there is no usable number. */
export function telHref(phone: string | null | undefined): string | null {
  const digits = dialDigits(phone);
  return digits ? `tel:+${digits}` : null;
}

/** `https://wa.me/919999900011`, or null when there is no usable number. */
export function waHref(phone: string | null | undefined): string | null {
  const digits = dialDigits(phone);
  return digits ? `https://wa.me/${digits}` : null;
}
