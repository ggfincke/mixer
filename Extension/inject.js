// Extension/inject.js
// scales every audio/video element's volume by a per-tab multiplier w/o the page noticing

(() => {
  if (window.__mixer) return;

  const proto = HTMLMediaElement.prototype;
  const native = Object.getOwnPropertyDescriptor(proto, "volume");
  // the volume each element believes it has; the real one is this times the multiplier
  const own = new WeakMap();
  let multiplier = 1;

  Object.defineProperty(proto, "volume", {
    configurable: true,
    get() {
      return own.has(this) ? own.get(this) : native.get.call(this);
    },
    set(value) {
      own.set(this, value);
      native.set.call(this, value * multiplier);
    },
  });

  const apply = (element) => {
    if (!(element instanceof HTMLMediaElement)) return;
    if (!own.has(element)) own.set(element, native.get.call(element));
    native.set.call(element, own.get(element) * multiplier);
  };

  // elements the page never sets a volume on start at 1; catch them as they start playing
  document.addEventListener("loadstart", (event) => apply(event.target), true);
  document.addEventListener("play", (event) => apply(event.target), true);

  window.__mixer = {
    setVolume(value) {
      multiplier = value;
      document.querySelectorAll("audio, video").forEach(apply);
    },
  };
})();
