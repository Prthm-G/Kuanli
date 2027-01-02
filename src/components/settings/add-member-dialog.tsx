'use client';

// ============================================================
// AddMemberDialog + LoginCredentials
//
// Add member: name + phone number + role → POST /api/account/members.
// The server returns a one-time password, shown here ONCE. The admin
// copies it or sends it on WhatsApp; the member signs in with it and
// picks their own password. The phone number is the login ID, so a
// counsellor's WhatsApp number is asked for once. Re-adding a removed
// member's number brings their old login back.
//
// LoginCredentials is the "send this to them" panel, shared with the
// Reset password flow in the Members tab.
//
// Counsellor (R2, Option 1): the dialog also asks for Branch and
// WhatsApp number (rotation-form.tsx), and once the login exists calls
// add_counsellor for the lead rotation entry. If that fails the login
// stays made and the dialog holds a "Finish adding to rotation" step
// with a Retry. The entry stays inactive until they join the Telegram
// leads bot, so the join link is shown here, once.
// ============================================================

import { useState } from 'react';
import { toast } from 'sonner';
import { Copy, Loader2, MessageCircle, Sparkles } from 'lucide-react';

import { Button, buttonVariants } from '@/components/ui/button';
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select';
import { phoneLoginId } from '@/lib/auth/username';
import { roleLabel } from './role-meta';
import {
  isStrayClose,
  RotationFields,
  RotationJoin,
  useRotationForm,
  type RotationOutcome,
} from './rotation-form';

type MemberRole = 'admin' | 'agent' | 'viewer';

const ROLE_DESCRIPTIONS: Record<MemberRole, string> = {
  admin: 'Can add teammates, manage settings, send messages, and edit data.',
  agent: 'Can use every feature (inbox, contacts, broadcasts) but not settings.',
  viewer: 'Read-only access across the app.',
};

export interface IssuedCredentials {
  login: string;
  password: string;
}

function credentialsMessage(c: IssuedCredentials): string {
  const origin = typeof window !== 'undefined' ? window.location.origin : '';
  return [
    'Your Kuanli login',
    `Login ID: ${c.login}`,
    `One-time password: ${c.password}`,
    `Sign in at ${origin}/login and choose your own password.`,
  ].join('\n');
}

export function LoginCredentials({ credentials }: { credentials: IssuedCredentials }) {
  const message = credentialsMessage(credentials);

  async function copy() {
    try {
      await navigator.clipboard.writeText(message);
      toast.success('Copied');
    } catch {
      toast.error('Copy failed. Select the text and copy it by hand.');
    }
  }

  return (
    <div className="space-y-3 py-2">
      <dl className="grid grid-cols-[auto_1fr] items-center gap-x-4 gap-y-2 rounded-md border border-border bg-muted px-3 py-2 text-sm">
        <dt className="text-muted-foreground">Login ID</dt>
        <dd className="font-mono text-foreground">{credentials.login}</dd>
        <dt className="text-muted-foreground">One-time password</dt>
        <dd className="font-mono text-base tracking-wider text-foreground select-all">
          {credentials.password}
        </dd>
      </dl>

      <div className="rounded-md border border-amber-500/50 bg-amber-500/15 px-3 py-2 text-xs text-amber-200">
        <strong className="font-semibold text-amber-100">Send it now.</strong>{' '}
        This password is shown only once. If it&apos;s lost, use Reset password
        to issue a new one.
      </div>

      <div className="flex gap-2">
        <Button
          type="button"
          onClick={copy}
          className="flex-1 bg-primary hover:bg-primary/90 text-primary-foreground"
        >
          <Copy className="size-4" />
          Copy message
        </Button>
        <a
          href={`https://wa.me/?text=${encodeURIComponent(message)}`}
          target="_blank"
          rel="noreferrer noopener"
          className={buttonVariants({
            variant: 'outline',
            className: 'flex-1 border-border text-muted-foreground hover:bg-muted',
          })}
        >
          <MessageCircle className="size-4" />
          Send via WhatsApp
        </a>
      </div>
    </div>
  );
}

interface AddMemberDialogProps {
  open: boolean;
  onOpenChange: (open: boolean) => void;
  /** Called after a successful add so the parent reloads the roster. */
  onCreated: () => void;
}

export function AddMemberDialog({ open, onOpenChange, onCreated }: AddMemberDialogProps) {
  const [fullName, setFullName] = useState('');
  const [phone, setPhone] = useState('');
  const [role, setRole] = useState<MemberRole>('agent');
  const [submitting, setSubmitting] = useState(false);
  const [result, setResult] = useState<
    (IssuedCredentials & { restored: boolean; profileId: string | null }) | null
  >(null);
  // Counsellor only: the rotation entry, and what add_counsellor did.
  const isCounsellor = role === 'agent';
  const rotation = useRotationForm(open && isCounsellor, fullName);
  // The login ID. A counsellor's is the WhatsApp number of the rotation form.
  const username = phoneLoginId(isCounsellor ? rotation.waNumber : phone);
  const [outcome, setOutcome] = useState<RotationOutcome | null>(null);
  const joined = outcome && outcome.kind !== 'error' ? outcome : null;
  const needsRetry = !!result && isCounsellor && outcome?.kind === 'error';

  function reset() {
    setFullName('');
    setPhone('');
    setRole('agent');
    setSubmitting(false);
    setResult(null);
    setOutcome(null);
    rotation.reset();
  }

  function close() {
    // The one-time password and join code are never kept across opens.
    reset();
    onOpenChange(false);
  }

  async function addToRotation(profileId: string | null) {
    const out = await rotation.submit(profileId);
    setOutcome(out);
    if (out.kind === 'error') {
      toast.error('Login created, but not added to the lead rotation');
    }
  }

  async function handleCreate() {
    setSubmitting(true);
    try {
      const res = await fetch('/api/account/members', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ fullName, username, role }),
      });
      const payload = await res.json().catch(() => ({}));
      if (!res.ok) {
        toast.error(payload.error || 'Failed to add member');
        return;
      }
      // The login exists from here on, whatever the rotation step does.
      const profileId = typeof payload.profileId === 'string' ? payload.profileId : null;
      setResult({
        login: payload.login,
        password: payload.password,
        restored: payload.restored === true,
        profileId,
      });
      onCreated();
      if (isCounsellor) await addToRotation(profileId);
    } catch (err) {
      console.error('[AddMemberDialog] create error:', err);
      toast.error('Could not reach the server');
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <Dialog
      open={open}
      onOpenChange={(next, details) => {
        // A join code is shown once: a stray click or Esc must not drop it.
        if (!next && joined?.kind === 'code' && isStrayClose(details.reason)) {
          details.cancel();
          return;
        }
        if (!next) close();
        else onOpenChange(true);
      }}
    >
      <DialogContent className="bg-popover border-border sm:max-w-md">
        {result ? (
          <>
            <DialogHeader>
              <DialogTitle className="flex items-center gap-2 text-popover-foreground">
                <Sparkles className="size-4 text-primary" />
                {needsRetry
                  ? 'Finish adding to rotation'
                  : result.restored
                    ? 'Member re-added'
                    : 'Member added'}
              </DialogTitle>
              <DialogDescription className="text-muted-foreground">
                {result.restored
                  ? 'This number belonged to a removed member. Their old login is back, with a new one-time password.'
                  : 'Send these details to your teammate. They choose their own password the first time they sign in.'}
              </DialogDescription>
            </DialogHeader>
            <LoginCredentials credentials={result} />
            {joined && <RotationJoin outcome={joined} />}
            {needsRetry && outcome?.kind === 'error' && (
              <div className="space-y-4">
                <div className="rounded-md border border-red-500/40 bg-red-500/10 px-3 py-2 text-sm text-red-300">
                  <strong className="font-semibold">The login was created</strong>, but
                  they were not added to the lead rotation: {outcome.error}
                </div>
                {result.profileId && <RotationFields form={rotation} idPrefix="member-rotation" />}
              </div>
            )}
            <DialogFooter className="bg-popover border-border">
              {needsRetry ? (
                <>
                  <Button
                    variant="outline"
                    onClick={close}
                    className="border-border text-muted-foreground hover:bg-muted"
                  >
                    Skip for now
                  </Button>
                  {result.profileId && (
                    <Button
                      onClick={() => void addToRotation(result.profileId)}
                      disabled={!rotation.ready || rotation.submitting}
                      className="bg-primary hover:bg-primary/90 text-primary-foreground"
                    >
                      {rotation.submitting ? (
                        <>
                          <Loader2 className="size-4 animate-spin" />
                          Retrying...
                        </>
                      ) : (
                        'Retry'
                      )}
                    </Button>
                  )}
                </>
              ) : (
                <Button
                  onClick={close}
                  className="bg-primary hover:bg-primary/90 text-primary-foreground"
                >
                  Done
                </Button>
              )}
            </DialogFooter>
          </>
        ) : (
          <>
            <DialogHeader>
              <DialogTitle className="text-popover-foreground">Add a member</DialogTitle>
              <DialogDescription className="text-muted-foreground">
                They sign in with their phone number. Kuanli gives you a one-time
                password to send them.
              </DialogDescription>
            </DialogHeader>

            <div className="space-y-4 py-2">
              <div className="space-y-2">
                <Label htmlFor="member-name" className="text-muted-foreground">
                  Name
                </Label>
                <Input
                  id="member-name"
                  placeholder="e.g. Simran"
                  value={fullName}
                  onChange={(e) => setFullName(e.target.value)}
                  maxLength={80}
                  className="bg-muted border-border text-foreground placeholder:text-muted-foreground"
                />
              </div>

              <div className="space-y-2">
                <Label id="member-role-label" className="text-muted-foreground">
                  Role
                </Label>
                <Select value={role} onValueChange={(v) => v && setRole(v as MemberRole)}>
                  <SelectTrigger
                    aria-labelledby="member-role-label"
                    className="w-full bg-muted border-border text-foreground"
                  >
                    <SelectValue>{roleLabel}</SelectValue>
                  </SelectTrigger>
                  <SelectContent>
                    <SelectItem value="admin">Admin</SelectItem>
                    <SelectItem value="agent">Counsellor</SelectItem>
                    <SelectItem value="viewer">Viewer</SelectItem>
                  </SelectContent>
                </Select>
                <p className="text-xs text-muted-foreground">{ROLE_DESCRIPTIONS[role]}</p>
              </div>

              {!isCounsellor && (
                <div className="space-y-2">
                  <Label htmlFor="member-phone" className="text-muted-foreground">
                    Phone number
                  </Label>
                  <div className="flex items-center gap-2">
                    <span className="text-sm text-muted-foreground">+91</span>
                    <Input
                      id="member-phone"
                      inputMode="numeric"
                      placeholder="10 digits"
                      value={phone}
                      onChange={(e) => setPhone(e.target.value)}
                      maxLength={16}
                      className="bg-muted border-border text-foreground font-mono placeholder:text-muted-foreground"
                    />
                  </div>
                  <p
                    className={`text-xs ${phone.trim() && !username ? 'text-red-400' : 'text-muted-foreground'}`}
                  >
                    {phone.trim() && !username
                      ? 'Enter a 10-digit Indian mobile number.'
                      : 'This is their login ID.'}
                  </p>
                </div>
              )}

              {isCounsellor && (
                <>
                  <RotationFields form={rotation} idPrefix="member-rotation" />
                  <p className="text-xs text-muted-foreground">
                    The WhatsApp number is also their login ID.{' '}
                    They join the lead rotation switched off. It turns on once
                    they join the Telegram leads bot and you switch on Takes
                    leads.
                  </p>
                </>
              )}
            </div>

            <DialogFooter className="bg-popover border-border">
              <Button
                variant="outline"
                onClick={close}
                className="border-border text-muted-foreground hover:bg-muted"
              >
                Cancel
              </Button>
              <Button
                onClick={handleCreate}
                disabled={
                  submitting ||
                  !fullName.trim() ||
                  !username ||
                  (isCounsellor && !rotation.ready)
                }
                className="bg-primary hover:bg-primary/90 text-primary-foreground"
              >
                {submitting ? (
                  <>
                    <Loader2 className="size-4 animate-spin" />
                    Adding...
                  </>
                ) : (
                  'Add member'
                )}
              </Button>
            </DialogFooter>
          </>
        )}
      </DialogContent>
    </Dialog>
  );
}
