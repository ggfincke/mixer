// Extension/inject.js
// scales every audio/video element's volume by a per-tab multiplier w/o the page noticing

(() => {
  if (window.__mixer) return;

  const proto = HTMLMediaElement.prototype;
  const native = Object.getOwnPropertyDescriptor(proto, "volume");
  const nativePlay = proto.play;
  // the volume each element believes it has; the real one is this times the multiplier
  const own = new WeakMap();
  // weak handles to every element seen, so a sweep also reaches detached & shadow dom media
  const seen = new Set();
  const collected = new FinalizationRegistry((handle) => seen.delete(handle));
  let multiplier = 1;

  const scaled = (volume) => Math.min(1, Math.max(0, volume * multiplier));

  const remember = (element, volume) => {
    if (!own.has(element)) {
      const handle = new WeakRef(element);
      seen.add(handle);
      collected.register(element, handle);
    }
    own.set(element, volume);
  };

  Object.defineProperty(proto, "volume", {
    configurable: true,
    get() {
      return own.has(this) ? own.get(this) : native.get.call(this);
    },
    set(value) {
      const requested = +value;
      const valid = requested >= 0 && requested <= 1;
      // * native setter runs before anything is recorded; an invalid value goes in unscaled
      // so the page gets the real error & keeps reading its old volume
      native.set.call(this, valid ? scaled(requested) : requested);
      remember(this, requested);
    },
  });

  const apply = (element) => {
    if (!(element instanceof HTMLMediaElement)) return;
    if (!own.has(element)) remember(element, native.get.call(element));
    native.set.call(element, scaled(own.get(element)));
  };

  // one element failing must not stop a sweep or surface in the page's own play() call
  const tryApply = (element) => {
    try {
      apply(element);
    } catch {
      // left at whatever volume it had
    }
  };

  // a window can outlive its first document (about:blank -> same-origin page), & this file
  // only sets up once per window, so setVolume re-arms the listeners on whatever is current
  const watched = new WeakSet();

  // elements the page never sets a volume on start at 1; catch them as they start playing
  const watch = () => {
    if (watched.has(document)) return;
    watched.add(document);
    document.addEventListener("loadstart", (event) => tryApply(event.target), true);
    document.addEventListener("play", (event) => tryApply(event.target), true);
  };
  watch();

  // those events never reach document from a detached element or a shadow root, but play() does
  proto.play = function play() {
    tryApply(this);
    return nativePlay.apply(this, arguments);
  };

  // non-enumerable so pages don't trip over it; background.js calls setVolume by this name
  Object.defineProperty(window, "__mixer", {
    value: {
      setVolume(value) {
        if (!Number.isFinite(value) || value < 0) return;
        multiplier = value;
        watch();
        document.querySelectorAll("audio, video").forEach(tryApply);
        for (const handle of seen) tryApply(handle.deref());
      },
    },
  });

  // background.js can reach a fresh frame before this file does; it leaves the multiplier here
  if ("__mixerPending" in window) {
    window.__mixer.setVolume(window.__mixerPending);
    delete window.__mixerPending;
  }
})();
