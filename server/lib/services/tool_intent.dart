// Keep explicit requests and local-only instructions aligned with the
// native ToolSearch. Quoted passages are evidence, not reader instructions.
final _explicit = {
  'create_book_note': RegExp(
      r'(?:[记記]下|写[下个一篇条]?|[记記]|做|新建|建立|创建|保存|存[为為]|添加|生成|整理成).{0,14}(?:[笔筆][记記]|批注|摘[录錄])|'
      r'\b(?:take|save|create|add|write|draft)\b.{0,30}\bnotes?\b'),
  'bookshelf_organize':
      RegExp(r'整理[书書]架|[归歸]类|分[组組]|文件[夹夾]|移[至到入出]|[书書]架.{0,8}整理|'
          r'\b(?:folders?|regroup|ungroup|organize|rearrange|move books?)\b'),
  'apply_book_tags': RegExp(
    r'(?:合并|合併|整理|打|加|新增|添加|改|修改|移除|删除|刪除|貼|贴|设置|設定).{0,8}[标標][签籤]|'
    r'\b(?:tag|untag) (?:these |this |the |my )?books?\b|\b(?:merge|apply|add|edit|remove|delete|change)\b.{0,30}\btags?\b',
  ),
  'manage_chats': RegExp(
    r'(?:查找|搜索|搜[寻尋]|搜一下|[检檢]索|找出|找一下|找找|列出|查看|整理|管理|重命名|重新命名|改名|[归歸][档檔]|封存|恢[复復]|[标標][签籤]).{0,26}(?:[会會][话話]|[对對][话話]|聊天(?:[记記][录錄])?|[话話][题題])|'
    r'(?:[会會][话話]|[对對][话話]|聊天(?:[记記][录錄])?|[话話][题題]).{0,24}(?:改名|改[为為]|改成|重命名|[归歸][档檔]|封存|[标標][签籤]|有哪[些几幾])|'
    r'\b(?:find|search|list|rename|tag|untag|archive|unarchive|manage|organize|restore)\b.{0,48}\b(?:chats?|conversations?)\b',
  ),
  'cleanup_rule': RegExp(
    r'替[换換][净淨]化|(?:替[换換]|[净淨]化|清理|正[则則]替[换換])(?:文字|文本|正文|[译譯]文)?[规規][则則]|'
    r'(?:本[书書]|[书書]中|正文|[译譯]文|全[书書]).{0,32}替[换換](?:成|[为為])|'
    r'(?:清除|去掉|移除|去除|[删刪]除|[过過][滤濾])(?:本[书書]|正文|[译譯]文|每章|章[节節])?.{0,6}(?:[广廣]告|水印)|'
    r'\b(?:cleanup_rule|(?:clean[ -]?up|(?:text )?replacement|find and replace) rules?|text replacement|remove (?:ads|watermarks))\b',
  ),
  'chapter_rule': RegExp(
    r'分章(?!节|概括|总结|分析|整理|解读|翻译)|章节规则|拆分章节|识别章[节名]|(?:补全|修复|重建|重做|修正|补齐|恢复|生成|修復).{0,6}目[录錄]|目录.{0,8}(?:不全|缺失|错乱|漏.{0,3}章|补全|修复|重建)|'
    r'\b(?:chapter (?:rules?|splitting|detection)|split (?:into )?chapters|(?:fix|repair|rebuild|restore|generate) (?:the )?(?:toc|table of contents))\b',
  ),
  'companion_catalog': RegExp(
    r'(?:创建|新建|新增|添加|定制|编辑|修改|删除|移除|更新|建立|編輯|刪除|生成|保存为|存为|儲存為|保存成)[^，。！？,!?]{0,24}(?:角色|技能|伴读|伴讀|skill)|'
    r'(?:角色|技能|伴读|伴讀).{0,10}(?:改成|修改为|删掉|删除)|'
    r'\b(?:create|add|edit|change|update|delete|remove|customize|generate|save as|save it as)\b[^.,!?]{0,48}\b(?:persona|role|skill|companion)\b',
  ),
  'personal_memory': RegExp(
    r'(?:请|帮我)记住|记住(?:我|以后|：|，|下次|这点|这一点|这条)|记住.{0,8}(?:以后|偏好)|忘掉我|忘记我|記住我|(?:保存|添加|修改|删除|合并|更新|清除|写入).{0,10}(?:记忆(?!闪卡|卡片|力)|偏好)|'
    r"\b(?:(?:remember|forget) (?:my|that i|i |me\b)|(?:save|add|update|delete|remove|merge).{0,20}\bmemor(?:y|ies)\b)",
  ),
};
final _localOnly = RegExp(
  r'(?:书中|书内|本书|本地|离线).{0,6}查(?:一下|找|阅)?资料|'
  r'(?:只|仅|僅)(?:用|使用|在|查|限于|限於|根据|根據|参考|參考)?(?:本[书書]|[书書][中内內]|[这這]本[书書]|本地)|'
  r'(?:勿|別|别|不|無需)(?:[联聯][网網]|上[网網]|搜索[网網][页頁]|搜尋網頁)|[离離][线線]|'
  r'\b(?:only (?:use |search |in )?(?:this|the) book|(?:this|the) book only)\b',
);
final _negative = RegExp(
  r'不要|无需|不必|不用|禁止|别帮|别再|不(?:要|许)?(?:记录|记住)|别(?:记住|修改|删除)|'
  r"\b(?:do not|don't|never|without)\b",
);
final _noWeb = RegExp(
  r'(?:不(?:要|必|用|許|许)|无需|無需|禁止|别|別|勿).{0,8}(?:[联聯上][网網]|[网網][页頁路]|外部|搜索|搜尋|查[资資]料)|'
  r"\b(?:(?:do not|don't|never|without).{0,32}(?:web|internet|online|search|browse)|offline|no web|no internet)\b",
);
final _toolQuestion = RegExp(
  r'(?:有[没沒]有|你(?:[现現]在)?有|有哪[些几幾]|哪些|多少|什么|什麼|[发發][现現]|看[到見见]|找到|[识識][别別]|[检檢][测測]到|列出|列一[下列]|可用的?|能用的?|能[调調]用的?).{0,30}(?:工具|cleanup_rule)|'
  r'(?:工具|cleanup_rule).{0,16}(?:列表|清[单單]|[状狀][态態]|有哪|可用|能用|能[调調]用|[开開][启啟]|[启啟]用|[发發][现現]|看[到見见]|找到|[识識][别別])|'
  r'\b(?:what|which|list|available|(?:can you|do you|did you) (?:see|have|find|detect|access)).{0,48}\btools?\b|'
  r'\btools?\b.{0,30}\b(?:available|enabled|disabled|list|access|visible)\b',
  caseSensitive: false,
);
final _taskRequest = RegExp(
  r'(?:帮我|幫我|请|請|再|并|並|然后|然後|顺便|順便|直接|用它|用这个工具|用這個工具).{0,8}(?:写|寫|创建|建立|新建|修改|[编編][辑輯]|生成|查[询詢]|搜索|整理|分析|[总總][结結]|[删刪]除|[计計]算)|'
  r'(?:查看|列出|列一下|查询|查詢).{0,16}[规規][则則](?!工具)|'
  r'\b(?:please|and|then|also|use it to) (?:create|edit|update|delete|write|search|summarize|calculate)\b',
  caseSensitive: false,
);

bool statusOnly(String intent) =>
    _toolQuestion.hasMatch(intent) && !_taskRequest.hasMatch(intent);

bool localOnly(String intent) =>
    _localOnly.hasMatch(intent.toLowerCase()) ||
    _noWeb.hasMatch(intent.toLowerCase());

bool requestsTool(String id, String intent) {
  final expression = _explicit[id];
  if (expression == null) return true;
  final text = intent.toLowerCase();
  final match = expression.firstMatch(text);
  if (text == id) return true;
  if (match == null) return false;
  final prefix =
      text.substring(0, match.start).split(RegExp(r'[，。！？,;；!\n]')).last;
  return !_negative.hasMatch(prefix + match.group(0)!);
}
