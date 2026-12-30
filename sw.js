// ScoutPath · service worker mínimo.
// Sube el número de CACHE cuando cambies iconos o manifest.
const CACHE = 'scoutpath-v4';
const BASICOS = ['./', 'index.html', 'manifest.json', 'icon-192.png', 'icon-512.png',
  'lib/portada.svg', 'lib/portada-movil.svg', 'lib/nationalpark-latin.woff2'];

self.addEventListener('install', function (e) {
  e.waitUntil(caches.open(CACHE).then(function (c) { return c.addAll(BASICOS); }));
  self.skipWaiting();
});

self.addEventListener('activate', function (e) {
  e.waitUntil(
    caches.keys()
      .then(function (ks) { return Promise.all(ks.filter(function (k) { return k !== CACHE; }).map(function (k) { return caches.delete(k); })); })
      .then(function () { return self.clients.claim(); })
  );
});

self.addEventListener('fetch', function (e) {
  var req = e.request, url = new URL(req.url);
  // Supabase y la comprobación de versión: siempre a la red
  if (req.method !== 'GET' || url.origin !== location.origin || url.searchParams.has('chk')) return;

  // La página: red primero, saltándose la caché del navegador
  if (req.mode === 'navigate') {
    e.respondWith(
      fetch(req.url, { cache: 'no-cache' }).then(function (r) {
        var copia = r.clone();
        caches.open(CACHE).then(function (c) { c.put('index.html', copia); });
        return r;
      }).catch(function () { return caches.match('index.html'); })
    );
    return;
  }

  // Iconos y demás archivos propios: caché primero
  e.respondWith(
    caches.match(req).then(function (hit) {
      return hit || fetch(req).then(function (r) {
        var copia = r.clone();
        caches.open(CACHE).then(function (c) { c.put(req, copia); });
        return r;
      });
    })
  );
});