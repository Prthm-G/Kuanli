import type { Message } from '@/types';

/**
 * Who sent an outgoing message (migration 118): the login's name, or that it
 * was typed on a counsellor's own phone, where WhatsApp does not say by whom.
 * Null for the student, the bot, and anything stored before this was recorded.
 */
export function senderLabel(
  message: Pick<Message, 'sender_type' | 'sender_id' | 'sent_via'>,
  names: ReadonlyMap<string, string>
): string | null {
  if (message.sender_type !== 'agent') return null;
  if (message.sent_via === 'phone') return 'Sent from phone';
  if (!message.sender_id || names.size === 0) return null; // names still loading
  return names.get(message.sender_id) || 'Removed login';
}

/** "Chrome 160 on Windows" from a browser's user agent; null when unknown. */
export function browserLabel(userAgent: string | null): string | null {
  if (!userAgent) return null;
  const b =
    /(Edg|OPR|SamsungBrowser|Firefox|FxiOS|CriOS|Chrome)\/(\d+)/.exec(
      userAgent.replace(/Chrome\/\d+(?=.*(Edg|OPR|SamsungBrowser)\/)/, '')
    ) ?? /(Version)\/(\d+).*Safari/.exec(userAgent);
  const names: Record<string, string> = {
    Edg: 'Edge',
    OPR: 'Opera',
    SamsungBrowser: 'Samsung Internet',
    FxiOS: 'Firefox',
    CriOS: 'Chrome',
    Version: 'Safari',
  };
  const os = /iPhone|iPad/.test(userAgent)
    ? 'iPhone or iPad'
    : /Android/.test(userAgent)
      ? 'Android'
      : /Windows/.test(userAgent)
        ? 'Windows'
        : /Mac OS X/.test(userAgent)
          ? 'Mac'
          : /Linux/.test(userAgent)
            ? 'Linux'
            : null;
  if (!b) return os;
  const name = `${names[b[1]] ?? b[1]} ${b[2]}`;
  return os ? `${name} on ${os}` : name;
}
