import { createElement as h, useEffect, useState } from 'react';
import { describe, expect, it, vi } from 'vitest';

import { createEffectRoot } from './effect-root';

describe('createEffectRoot', () => {
  it('runs effects, re-renders on state, and cleans up on unmount', async () => {
    const cleanup = vi.fn();
    function Probe({ label }: { label: string }) {
      const [ready, setReady] = useState(false);
      useEffect(() => {
        void Promise.resolve().then(() => setReady(true));
        return cleanup;
      }, []);
      return h(
        'div',
        { className: 'box' },
        h('p', null, ready ? `${label} ready` : 'waiting'),
        ready ? h('button', { type: 'button' }, 'Go') : null
      );
    }

    const root = await createEffectRoot();
    await root.render(h(Probe, { label: 'one' }));
    expect(root.text()).toBe('one readyGo');
    await root.render(h(Probe, { label: 'two' }));
    expect(root.text()).toBe('two readyGo');
    await root.unmount();
    expect(cleanup).toHaveBeenCalledTimes(1);
    expect(root.text()).toBe('');
  });

  it('clicks a button by its text', async () => {
    function Probe() {
      const [count, setCount] = useState(0);
      return h(
        'div',
        null,
        h('p', null, `clicked ${count}`),
        h(
          'button',
          { type: 'button', onClick: () => setCount(count + 1) },
          'Add'
        )
      );
    }

    const root = await createEffectRoot();
    await root.render(h(Probe));
    await root.click('Add');
    await root.click('Add');
    expect(root.text()).toBe('clicked 2Add');
    await expect(root.click('Missing')).rejects.toThrow(/No button/);
    await root.unmount();
  });

  it('delivers window events to the listeners a component added', async () => {
    function Probe() {
      const [count, setCount] = useState(0);
      useEffect(() => {
        const onFocus = () => setCount((n) => n + 1);
        window.addEventListener('focus', onFocus);
        return () => window.removeEventListener('focus', onFocus);
      }, []);
      return h('p', null, `focus ${count}`);
    }

    const root = await createEffectRoot();
    await root.render(h(Probe));
    await root.fire('focus');
    await root.fire('focus');
    expect(root.text()).toBe('focus 2');
    await root.unmount();
  });
});
