import type { Message } from '@/types';

/** "Vinny @vinny25": the display name, which a member can change, with the username, which they cannot. */
export function loginLabel(
  name: string | null | undefined,
  login: string | null | undefined
): string | null {
  if (!login) return name || null;
  return name ? `${name} @${login}` : `@${login}`;
}

/**
 * Who sent an outgoing message, as the database stamped it (migration 118), or
 * that it was typed on a counsellor's own phone, where WhatsApp does not say by
 * whom. Null for the student, the bot, and anything stored before 118.
 */
export function senderLabel(
  message: Pick<
    Message,
    'sender_type' | 'sender_name' | 'sender_login' | 'sent_via'
  >
): string | null {
  if (message.sender_type !== 'agent') return null;
  if (message.sent_via === 'phone') return 'Sent from phone';
  return loginLabel(message.sender_name, message.sender_login);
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
