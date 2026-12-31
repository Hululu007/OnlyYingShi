import pathlib,re,subprocess
p=pathlib.Path('lib/ui/pages/player_page.dart'); s=p.read_text()
orig=subprocess.check_output(['git','show','HEAD:lib/ui/pages/player_page.dart'],text=True).splitlines(True)
seg=''.join(orig[5867:6009])
# more sheet: chips -> rows
seg=seg.replace('Wrap(','Column(')
seg=re.sub(r'\s*(spacing|runSpacing):[^,\n]+,','',seg)
seg=seg.replace('ActionChip(','_moreChipRow(')
if '_showSpeedSheet' not in s:
 s=s.replace('  bool get _canSwitchQualityOrRoute',seg+'  bool get _canSwitchQualityOrRoute',1)
adapter='''  Widget _moreChipRow({Key? key, required Widget label, required VoidCallback onPressed}) {
    final text = label is Text ? (label.data ?? '') : '';
    final parts = text.split(RegExp(r'[:：]'));
    final title = parts.first.trim();
    final value = parts.length > 1 ? parts.sublist(1).join(':').trim() : '';
    IconData icon = Icons.tune_rounded;
    if (title.contains('杜比')) icon = Icons.hdr_on_rounded;
    if (title.contains('内核')) icon = Icons.memory_rounded;
    if (title.contains('硬解') || title.contains('软解') || title.contains('解码')) icon = Icons.developer_board_rounded;
    if (title.contains('比例') || title.contains('画面')) icon = Icons.aspect_ratio_rounded;
    if (title.contains('画中画')) icon = Icons.picture_in_picture_alt_rounded;
    return ListTile(key: key, leading: Icon(icon), title: Text(title), trailing: Row(mainAxisSize: MainAxisSize.min, children: [if (value.isNotEmpty) Text(value), const Icon(Icons.chevron_right_rounded)]), onTap: onPressed);
  }
'''
if '_moreChipRow' not in s.split('_showSpeedSheet')[0]:
 s=s.replace('  Widget _skipControls',adapter+'  Widget _skipControls',1)
s=s.replace('_showHint(','_showHudHint(')
s=re.sub(r'_formatSkipSec\(([^)]+)\)',r'_formatPlaybackTime(\1 * 1000)',s)
# skipControls locals + real storage API
s=re.sub(r'(Widget _skipControls\(BuildContext \w+\) \{)',r"\1\n    final storage = widget.sourceManager.storage;\n    final key = widget.vod.vodKey;",s,count=1)
s=s.replace('vodKey','key')
s=re.sub(r'storage\.setSkipIntro\(key,\s*([^)]+)\)',r'storage.setVodSkipSettings(key, introSec: \1)',s)
s=re.sub(r'storage\.setSkipOutro\(key,\s*([^)]+)\)',r'storage.setVodSkipSettings(key, outroSec: \1)',s)
s=s.replace('storage.clearSkip(key)','storage.clearVodSkipSettings(key)')
p.write_text(s); print('FIX OK')
