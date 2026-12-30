/**
 * The Contacts page's message for a failed delete. Deleting a contact also
 * deletes their chats, and only an admin or the owner may delete a chat
 * (migration 116; 094 for a counsellor's own number). The database refuses the
 * whole delete with SQLSTATE P0094. Say so rather than a bare failure.
 */
export const CHAT_DELETE_CODE = 'P0094';

export function contactDeleteError(
  error: { code?: string; message?: string },
  count: number
): string {
  if (error.code === CHAT_DELETE_CODE) {
    return count > 1
      ? 'Nothing was deleted: at least one of these contacts has a chat. Only an admin or the owner can delete chats.'
      : 'This contact has a chat. Only an admin or the owner can delete it.';
  }
  return count > 1 ? 'Failed to delete contacts' : 'Failed to delete contact';
}
