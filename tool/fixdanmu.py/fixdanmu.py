import pathlib
p=pathlib.Path('lib/core/player/danmaku.dart'); s=p.read_text()
methods='''  static String normalizePlatformName(String raw) {
    final v = raw.trim().toLowerCase();
    if (v.isEmpty) return '';
    const map = {'iqiyi':'爱奇艺','qiyi':'爱奇艺','爱奇艺':'爱奇艺','migu':'咪咕视频','咪咕':'咪咕视频','tencent':'腾讯视频','qq':'腾讯视频','腾讯':'腾讯视频','youku':'优酷','优酷':'优酷','bilibili':'哔哩哔哩','bili':'哔哩哔哩','哔哩':'哔哩哔哩','mango':'芒果TV','mgtv':'芒果TV','芒果':'芒果TV','sohu':'搜狐视频','搜狐':'搜狐视频','pptv':'PP视频','letv':'乐视视频','le':'乐视视频','renren':'人人视频','acfun':'AcFun','netflix':'Netflix','disney':'Disney+'};
    for (final e in map.entries) { if (v.contains(e.key)) return e.value; }
    return raw.trim();
  }
  static String cleanCandidateTitle(String title) {
    var t = title.trim();
    t = t.replaceAll(RegExp(r'\s*(from|来源|平台)[:：\s]*[A-Za-z0-9_\-\u4e00-\u9fa5]+\s*$', caseSensitive: false), '');
    t = t.replaceAll(RegExp(r'\s*[\(\[【](iqiyi|migu|tencent|youku|bilibili|mango|mgtv|sohu|pptv|letv)[\)\]】]\s*$', caseSensitive: false), '');
    return t.trim();
  }
  static String candidatePlatformOf(DanmakuCandidate c) {
    final p = normalizePlatformName(c.platform);
    if (p.isNotEmpty) return p;
    final m = RegExp(r'(?:from|来源|平台)[:：\s]*([A-Za-z0-9_\-]+)', caseSensitive: false).firstMatch(c.title);
    if (m != null) return normalizePlatformName(m.group(1)!);
    final t = c.title.toLowerCase();
    for (final k in ['iqiyi','migu','tencent','youku','bilibili','mango','mgtv','sohu','pptv','letv','acfun','netflix','disney']) { if (t.contains(k)) return normalizePlatformName(k); }
    return '其他';
  }
'''
if 'normalizePlatformName' not in s:
 s=s.replace('class DanmakuCandidate {','class DanmakuCandidate {\n'+methods,1)
 s=s.replace('title: title,','title: cleanCandidateTitle(title),')
 p.write_text(s)
print('DANMU OK')
