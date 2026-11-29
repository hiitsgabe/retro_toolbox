/// The shortener family, which selects the bypass strategy in the in-app
/// browser. Most ad-gated links are AdLinkFly clones; safelink themes and
/// ShrinkMe pages need slightly different DOM handling.
enum ShortlinkKind {
  adlinkfly('AdLinkFly'),
  shrinkme('ShrinkMe'),
  wpsafelink('WP Safelink'),
  linkvertise('Linkvertise'),
  generic('Shortlink');

  const ShortlinkKind(this.label);

  final String label;
}

class DetectedShortlink {
  const DetectedShortlink({required this.url, required this.host, required this.kind});

  final String url;
  final String host;
  final ShortlinkKind kind;

  String get label => kind.label;
}

class _Rule {
  const _Rule(this.host, this.kind);

  final RegExp host;
  final ShortlinkKind kind;
}

// Host-only suffix matches (`(^|\.)` + anchored TLD) so `notshrinkme.io` and
// `shrinkme.io.evil.com` are never mistaken for a shortener.
final _rules = <_Rule>[
  _Rule(
    RegExp(r'(^|\.)shrinkme\.(io|us|site|cc|vip|dev|ink|click|me|pro|store|xyz|top|online|lol)$'),
    ShortlinkKind.shrinkme,
  ),
  _Rule(RegExp(r'(^|\.)shrinkearn\.(com|net|org)$'), ShortlinkKind.shrinkme),
  _Rule(RegExp(r'(^|\.)(themezon\.net|safelinkconverter\.com|sfl\.gl)$'), ShortlinkKind.wpsafelink),
  _Rule(
    RegExp(r'(^|\.)[a-z0-9-]*safelink[a-z0-9-]*\.(com|net|org|site|xyz|link|top)$'),
    ShortlinkKind.wpsafelink,
  ),
  _Rule(
    RegExp(
      r'(^|\.)(mrproblogger\.com|droplink\.co|clk\.sh|inshorturl\.com|youlinks\.in|adrinolinks\.in|'
      r'linkshortify\.com|lksfy\.com|bstlar\.com|omg10\.com|ez4short\.com|indianshortner\.com|'
      r'upfiles\.com|try2link\.com|tii\.ai|cuty\.io|za\.gl|za\.uy|urlshortx\.com|shortmoz\.link|'
      r'srt\.am|adfoc\.us|ouo\.io|ouo\.press|bc\.vc|sh\.st|festyy\.com|acortalink\.me|paster\.so|'
      r'adshnk\.com|go2\.pics|gplinks\.(com|in|co)|mdiskshortner\.(link|com))$',
    ),
    ShortlinkKind.adlinkfly,
  ),
  _Rule(
    RegExp(r'(^|\.)(exe\.io|exe\.app|exego\.app|exe-urls\.com|exnion\.com|exe-links\.com|exeygo\.com|exeylink\.com|falpus\.com)$'),
    ShortlinkKind.adlinkfly,
  ),
  _Rule(
    RegExp(r'(^|\.)(linkvertise\.(com|net)|link-to\.net|up-to-down\.net|direct-link\.net|file-link\.net)$'),
    ShortlinkKind.linkvertise,
  ),
  _Rule(
    RegExp(r'(^|\.)(loot-link\.com|lootlinks\.com|loot-links\.com|lootdest\.(com|org)|admaven\.com)$'),
    ShortlinkKind.linkvertise,
  ),
  _Rule(RegExp(r'(^|\.)(shrinke\.me|shrink\.me|urlsopen\.com|shortlinkto\.(com|top))$'), ShortlinkKind.generic),
];

const _adHosts = {
  'doubleclick.net',
  'googlesyndication.com',
  'googleadservices.com',
  'googletagmanager.com',
  'google-analytics.com',
  'adsterra.com',
  'propellerads.com',
  'popads.net',
  'popcash.net',
  'onclickads.net',
  'onclickalgo.com',
  'hai8g.com',
  'emperydefogs.com',
  'mgid.com',
  'taboola.com',
  'outbrain.com',
  'amazon-adsystem.com',
  'adcash.com',
  'push-notification.tools',
};

String _normalizeHost(String host) => host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');

/// The shortener a URL belongs to, or null when it is already a direct link.
DetectedShortlink? detectShortlink(String url) {
  final trimmed = url.trim();
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.host.isEmpty || (uri.scheme != 'http' && uri.scheme != 'https')) return null;
  final host = _normalizeHost(uri.host);
  for (final rule in _rules) {
    if (rule.host.hasMatch(host)) return DetectedShortlink(url: trimmed, host: host, kind: rule.kind);
  }
  return null;
}

/// Whether [host] is one of the shorteners in the registry.
bool isShortlinkHost(String host) {
  final normalized = _normalizeHost(host.trim());
  if (normalized.isEmpty) return false;
  return _rules.any((rule) => rule.host.hasMatch(normalized));
}

/// Whether [host] is a known ad/tracker origin. The bypass browser refuses to
/// follow these; a captured JSON "url" from an ad script is never a download.
bool isAdHost(String host) {
  final normalized = _normalizeHost(host.trim());
  if (normalized.isEmpty) return false;
  return _adHosts.any((ad) => normalized == ad || normalized.endsWith('.$ad'));
}

// Strong ad-network/tracker markers. Kept substring-based so campaign
// subdomains (`eu.adsrv.example`) cannot slip through, but narrow enough that
// normal file hosts (`downloads.`, `cdn.`) never match.
const _adTokens = [
  'adserver',
  'adservice',
  'adsystem',
  'adnetwork',
  'adnxs',
  'adform',
  'adroll',
  'adsterra',
  'adcash',
  'adcolony',
  'adkernel',
  'adpush',
  'adspyglass',
  'adsrv',
  'adskeeper',
  'admixer',
  'adotmob',
  'adriver',
  'advangelists',
  'adxcg',
  'adxcorp',
  'googlesyndication',
  'doubleclick',
  'googleadservices',
  'googletagmanager',
  'googletagservices',
  'propellerads',
  'popads',
  'popcash',
  'popmyads',
  'popundertotal',
  'onclickads',
  'onclickalgo',
  'clickadu',
  'clickaine',
  'hilltopads',
  'exoclick',
  'juicyads',
  'trafficjunky',
  'trafficstars',
  'plugrush',
  'mgid',
  'revcontent',
  'taboola',
  'outbrain',
  'zergnet',
  'bidvertiser',
  'buysellads',
  'infolinks',
  'media.net',
  'mediavine',
  'raptive',
  'ezoic',
  'sovrn',
  'sharethrough',
  'teads',
  'triplelift',
  'smartadserver',
  'criteo',
  'pubmatic',
  'rubiconproject',
  'indexexchange',
  'smaato',
  'mopub',
  'applovin',
  'unityads',
  'vungle',
  'chartboost',
  'inmobi',
  'ironsrc',
  'startapp',
  'tapjoy',
  'liftoff',
  'moloco',
  'digitalturbine',
  'fyber',
  'bidswitch',
  'spotx',
  'tremor',
  'quantserve',
  'scorecardresearch',
  'hotjar',
  'mouseflow',
  'clarity.ms',
  'branch.io',
  'appsflyer',
  'adjust.com',
  'kochava',
  'singular.net',
  'onesignal',
  'pushengage',
  'izooto',
  'sendpulse',
  'cleverpush',
  'wonderpush',
];

/// [isAdHost] plus a substring scan for ad-network and tracking hosts. Used
/// only to refuse navigation; an unknown ad domain can still appear until a
/// token for it is added here.
bool looksLikeAdHost(String host) {
  final normalized = _normalizeHost(host.trim());
  if (normalized.isEmpty) return false;
  if (isAdHost(normalized)) return true;
  return _adTokens.any(normalized.contains);
}

// Popunder networks rotate throwaway domains, but keep their URL shapes:
// `/afu.php?zoneid=` and `/4/<zone or hash>`.
final _adPath = RegExp(r'^/(afu\.php|4/([0-9]+|[0-9a-f]{32})/?)$');

/// [looksLikeAdHost] plus the URL shapes of popunder networks whose domains
/// change too often to list.
bool looksLikeAdUrl(Uri uri) => looksLikeAdHost(uri.host) || _adPath.hasMatch(uri.path);
