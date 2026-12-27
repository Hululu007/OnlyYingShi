/// Keeps credential-bearing source URLs out of plaintext persistence.
///
/// Subscription / bundle URLs may embed `user:pass@`. CupO-X originally
/// persisted them verbatim into shared_preferences (sites, subscription
/// URL, multi-repo manifest). This vault is the single scrub/restore
/// point for the graft:
///
/// * [remember] stores a real URL in secure storage keyed by the
///   bundle cache key of its stripped form, and returns the stripped
///   form safe for plaintext storage/display.
/// * [resolve] restores the real URL for a stripped one at fetch time
///   (loader entry, bundle download), so auth keeps working after a
///   restart without ever writing the secret to shared_preferences.
///
/// Scope honesty: this covers bundle URLs, the subscription URL and
/// multi-repo warehouse/route URLs. A single-site JS spider `apiUrl`
/// or a site `ext` token can still carry credentials in plaintext —
/// those paths have no restore hook yet and are called out in the
/// stage-2 report instead of being silently half-scrubbed (scrubbing
/// without restore would just break the site).
library;

import '../core/models/site_config.dart';
import '../core/sources/catpaw_bundle_host.dart';
import '../core/utils/http_client.dart';
import 'credential_store.dart';

class BundleCredentialVault {
  BundleCredentialVault(this._store);

  final CredentialStore _store;

  static String _keyFor(String strippedUrl) =>
      'bundle_url_${CatPawBundleHost.bundleCacheKey(strippedUrl)}';

  static bool hasUserInfo(String url) {
    final uri = Uri.tryParse(url.trim());
    return uri != null && uri.userInfo.isNotEmpty;
  }

  static String strip(String url) =>
      HttpClient.stripUserInfoForDisplay(url.trim());

  /// Stores [realUrl] in secure storage when it carries credentials
  /// and returns the stripped form. Credential-free URLs pass through
  /// unchanged (and nothing is written).
  Future<String> remember(String realUrl) async {
    final trimmed = realUrl.trim();
    if (!hasUserInfo(trimmed)) return trimmed;
    final stripped = strip(trimmed);
    try {
      await _store.save(_keyFor(stripped), trimmed);
    } catch (_) {
      // Secure storage unavailable: still return the stripped form so
      // the secret never lands in plaintext; auth may fail until the
      // user re-imports, which is the safe failure direction.
    }
    return stripped;
  }

  /// Host rememberer shape: keyed by an already-computed cache key.
  Future<void> rememberByCacheKey(String cacheKey, String realUrl) async {
    if (!hasUserInfo(realUrl)) return;
    await _store.save('bundle_url_$cacheKey', realUrl.trim());
  }

  /// Restores the real URL for [strippedUrl], or returns it unchanged
  /// when it already carries credentials / nothing was stored.
  Future<String> resolve(String strippedUrl) async {
    final trimmed = strippedUrl.trim();
    if (trimmed.isEmpty || hasUserInfo(trimmed)) return trimmed;
    try {
      final real = await _store.read(_keyFor(trimmed));
      if (real != null && real.trim().isNotEmpty) return real.trim();
    } catch (_) {}
    return trimmed;
  }

  /// Host resolver shape.
  Future<String?> resolveByCacheKey(String cacheKey, String bundleUrl) async {
    if (hasUserInfo(bundleUrl)) return bundleUrl;
    try {
      final real = await _store.read('bundle_url_$cacheKey');
      if (real != null && real.trim().isNotEmpty) return real.trim();
    } catch (_) {}
    return null;
  }

  /// Scrubs a persisted SiteConfig: bundle apiUrl userInfo (real URL
  /// remembered), warehouse/route URL userInfo. Returns the same
  /// instance when nothing needed scrubbing.
  Future<SiteConfig> scrubSite(SiteConfig site) async {
    var apiUrl = site.apiUrl;
    final parsed = CatPawBundleHost.parseBundleSiteUrl(apiUrl);
    if (parsed != null && hasUserInfo(parsed.bundleUrl)) {
      final stripped = await remember(parsed.bundleUrl);
      apiUrl = CatPawBundleHost.buildBundleSiteUrl(stripped, parsed.spiderPath);
    }
    final warehouse = hasUserInfo(site.warehouseUrl)
        ? await remember(site.warehouseUrl)
        : site.warehouseUrl;
    final route = hasUserInfo(site.routeUrl)
        ? await remember(site.routeUrl)
        : site.routeUrl;
    if (apiUrl == site.apiUrl &&
        warehouse == site.warehouseUrl &&
        route == site.routeUrl) {
      return site;
    }
    return site.copyWith(
      apiUrl: apiUrl,
      warehouseUrl: warehouse,
      routeUrl: route,
    );
  }

  Future<List<SiteConfig>> scrubSites(List<SiteConfig> sites) async {
    final out = <SiteConfig>[];
    for (final site in sites) {
      out.add(await scrubSite(site));
    }
    return out;
  }

  /// Scrubs every URL inside a multi-repo manifest.
  Future<MultiRepoConfig?> scrubManifest(MultiRepoConfig? config) async {
    if (config == null) return null;
    Future<String> scrub(String url) =>
        hasUserInfo(url) ? remember(url) : Future.value(url);
    return config.copyWith(
      rootUrl: await scrub(config.rootUrl),
      storeHouses: [
        for (final sh in config.storeHouses)
          StoreHouseItem(name: sh.name, url: await scrub(sh.url)),
      ],
      activeStoreHouseUrl: await scrub(config.activeStoreHouseUrl),
      routes: [
        for (final r in config.routes) r.copyWith(url: await scrub(r.url)),
      ],
      activeRouteUrl: await scrub(config.activeRouteUrl),
    );
  }
}
