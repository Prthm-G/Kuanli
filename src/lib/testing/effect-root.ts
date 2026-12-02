import { act, type ReactNode } from 'react';

/**
 * Test helper: mount a React tree so that effects run, in the plain node
 * environment the test suite uses (no jsdom, and no new dependency for it).
 *
 * `renderToStaticMarkup` never runs an effect, so a redirect or a refetch that
 * lives in `useEffect` cannot be tested with it. This mounts through
 * `react-dom/client` onto a stand-in DOM that is just big enough for simple
 * markup (elements, text, attributes) and for form controls to mount. The one
 * event it can send is a click on a button. Typing into a field is not
 * modelled: test those rules as plain functions instead.
 *
 * `window` is a bare stand-in too. Listeners added with
 * `window.addEventListener` are kept, and `fire('focus')` calls them.
 */

class FakeNode {
  parentNode: FakeNode | null = null;
  childNodes: FakeNode[] = [];
  readonly namespaceURI = 'http://www.w3.org/1999/xhtml';
  readonly style: Record<string, string> = {};
  readonly attributes: Record<string, string> = {};
  nodeValue: string | null = null;
  /** What React attached; it listens on the root container only. */
  readonly listeners: Array<{ type: string; fn: (event: object) => void }> = [];

  constructor(
    readonly nodeType: number,
    readonly nodeName: string,
    readonly ownerDocument: FakeDocument | null
  ) {}

  get tagName() {
    return this.nodeName;
  }
  get firstChild() {
    return this.childNodes[0] ?? null;
  }
  get lastChild() {
    return this.childNodes.at(-1) ?? null;
  }
  get nextSibling() {
    const siblings = this.parentNode?.childNodes ?? [];
    return siblings[siblings.indexOf(this) + 1] ?? null;
  }
  get textContent(): string {
    return this.nodeType === 3
      ? (this.nodeValue ?? '')
      : this.childNodes.map((c) => c.textContent).join('');
  }
  set textContent(text: string) {
    for (const child of this.childNodes) child.parentNode = null;
    this.childNodes = [];
    if (text) this.appendChild(this.ownerDocument!.createTextNode(text));
  }

  /** For `<select>`: React walks the options to apply `value`. */
  get options(): FakeNode[] {
    return this.childNodes.flatMap((c) =>
      c.nodeName === 'OPTION' ? [c] : c.options
    );
  }

  appendChild(child: FakeNode) {
    child.parentNode?.removeChild(child);
    child.parentNode = this;
    this.childNodes.push(child);
    return child;
  }
  insertBefore(child: FakeNode, before: FakeNode | null) {
    child.parentNode?.removeChild(child);
    child.parentNode = this;
    const at = before ? this.childNodes.indexOf(before) : -1;
    if (at < 0) this.childNodes.push(child);
    else this.childNodes.splice(at, 0, child);
    return child;
  }
  removeChild(child: FakeNode) {
    this.childNodes = this.childNodes.filter((c) => c !== child);
    child.parentNode = null;
    return child;
  }
  contains(other: FakeNode | null): boolean {
    for (let n = other; n; n = n.parentNode) if (n === this) return true;
    return false;
  }
  setAttribute(name: string, value: string) {
    this.attributes[name] = String(value);
  }
  removeAttribute(name: string) {
    delete this.attributes[name];
  }
  getAttribute(name: string) {
    return this.attributes[name] ?? null;
  }
  hasAttribute(name: string) {
    return name in this.attributes;
  }
  addEventListener(type: string, fn: (event: object) => void) {
    this.listeners.push({ type, fn });
  }
  removeEventListener() {}
  /** Every element below this one, in document order. */
  descendants(): FakeNode[] {
    return this.childNodes.flatMap((c) =>
      c.nodeType === 1 ? [c, ...c.descendants()] : []
    );
  }
}

class FakeDocument extends FakeNode {
  readonly body: FakeNode;
  readonly activeElement: FakeNode;
  readonly defaultView: { document: FakeDocument; HTMLIFrameElement: unknown };

  constructor() {
    super(9, '#document', null);
    this.body = new FakeNode(1, 'BODY', this);
    this.activeElement = this.body;
    this.defaultView = { document: this, HTMLIFrameElement: class {} };
  }
  createElement(tag: string) {
    return new FakeNode(1, tag.toUpperCase(), this);
  }
  createElementNS(_namespace: string, tag: string) {
    return new FakeNode(1, tag, this);
  }
  createTextNode(text: string) {
    const node = new FakeNode(3, '#text', this);
    node.nodeValue = text;
    return node;
  }
}

type Listener = (event: { type: string }) => void;

export interface EffectRoot {
  /** Render (or re-render) and let effects and pending promises settle. */
  render: (node: ReactNode) => Promise<void>;
  /** Let promises that resolved outside `render` reach the tree. */
  settle: () => Promise<void>;
  /** The text on screen. */
  text: () => string;
  /** Call the listeners added with `window.addEventListener(type, ...)`. */
  fire: (type: string) => Promise<void>;
  /** Click the button with exactly this text. Throws when there is none. */
  click: (label: string) => Promise<void>;
  unmount: () => Promise<void>;
}

/** Create a root. Call it inside a test, and `unmount()` at the end. */
export async function createEffectRoot(): Promise<EffectRoot> {
  const scope = globalThis as Record<string, unknown>;
  const listeners = new Map<string, Set<Listener>>();
  // React reads `window.event` to rank an update; app code adds listeners.
  // No `window.document`, so React DOM still takes its no-DOM paths.
  scope.window = {
    addEventListener: (type: string, fn: Listener) => {
      if (!listeners.has(type)) listeners.set(type, new Set());
      listeners.get(type)!.add(fn);
    },
    removeEventListener: (type: string, fn: Listener) => {
      listeners.get(type)?.delete(fn);
    },
  };
  scope.IS_REACT_ACT_ENVIRONMENT = true;

  const { createRoot } = await import('react-dom/client');
  const document = new FakeDocument();
  const container = document.createElement('div');
  const root = createRoot(container as unknown as Element);

  const tick = () => new Promise<void>((done) => setTimeout(done, 0));
  const settle = () => act(tick);

  return {
    render: async (node) => {
      await act(async () => {
        root.render(node);
        await tick();
      });
    },
    settle,
    text: () => container.textContent,
    fire: async (type) => {
      await act(async () => {
        for (const fn of [...(listeners.get(type) ?? [])]) fn({ type });
        await tick();
      });
    },
    click: async (label) => {
      const button = container
        .descendants()
        .find((n) => n.nodeName === 'BUTTON' && n.textContent === label);
      if (!button) throw new Error(`No button "${label}" on screen`);
      const event = {
        type: 'click',
        target: button,
        button: 0,
        bubbles: true,
        cancelable: true,
        defaultPrevented: false,
        preventDefault() {},
        stopPropagation() {},
      };
      await act(async () => {
        for (const l of container.listeners) {
          if (l.type === 'click') l.fn(event);
        }
        await tick();
      });
    },
    unmount: async () => {
      await act(async () => {
        root.unmount();
      });
      delete scope.window;
    },
  };
}
