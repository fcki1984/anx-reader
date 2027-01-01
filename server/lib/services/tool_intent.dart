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

final _toolCheck = RegExp(
  r'(?:[测測][试試]|自[检檢]|[检檢][测測]).{0,26}(?:所有|全部|每[个個]|各[个個]|全[部套]).{0,12}工具|'
  r'(?:所有|全部|每[个個]|各[个個])[^。！？]{0,20}工具.{0,12}(?:[测測][试試]|自[检檢]|[检檢][测測])|'
  r'\b(?:test|check|verify)\b.{0,24}\b(?:all|every)\b.{0,20}\btools?\b',
  caseSensitive: false,
);

bool checksAllTools(String intent) {
  final request = _toolCheck.firstMatch(intent);
  if (request == null) return false;
  final prefix =
      intent.substring(0, request.start).split(RegExp(r'[。！？,，]')).last;
  return !_negative.hasMatch(prefix.toLowerCase());
}

bool statusOnly(String intent) =>
    _toolQuestion.hasMatch(intent) && !_taskRequest.hasMatch(intent);

bool localOnly(String intent) {
  // “分别搜索” requests a search. Keep genuine prohibitions, including
  // “不要分别搜索”, “这部分别联网” and a later clause saying “别搜索”.
  final text = intent.toLowerCase().replaceAll(RegExp(r'(?<!部)分[别別]'), '分开');
  return _localOnly.hasMatch(text) || _noWeb.hasMatch(text);
}

final _currentNews = RegExp(
  r'最新|实时|即時|今日新闻|今天的新闻|突发新闻|\b(?:latest|breaking news|real[- ]time)\b|'
  r'(?:搜[索尋寻]|搜一下|[查找]一下|查查|[联聯][网網]查).{0,40}(?:消息|新[闻聞]|[动動][态態]|[资資][讯訊])',
  caseSensitive: false,
);
final _publicLookup = RegExp(
  r'[联聯上][网網](?:搜索|搜[寻尋]|查|找|搜|[检檢]索)|(?:搜索|[查搜]一?下?|搜[寻尋])(?:[网網][页頁路]|互[联聯][网網])|'
  r'\b(?:search|browse|check|look up) (?:the )?(?:web|internet|online)\b',
  caseSensitive: false,
);
// Naming the search feature in a help question doesn't require a live source.
final _searchHelp = RegExp(
  r'(?:如何|怎么|怎麼|为何|為何|什么是|什麼是|[设設]置|配置|[开開]启|[启啟]用|[关關][闭閉])'
  r'[^，。！？,;；!\n]{0,12}[联聯][网網](?:搜索|搜[寻尋]|[检檢]索)|'
  r'[联聯][网網](?:搜索|搜[寻尋]|[检檢]索)(?:功能|失败|失敗|[报報][错錯]|'
  r'怎么|怎麼|如何|[设設]置|无法|無法|.{0,16}(?:有什么区别|有什麼區別|有何不同))|'
  r'\b(?:how (?:to|do i) (?:enable|disable|configure)|what is the difference between)\b.{0,32}\b(?:web|online|internet)\b',
  caseSensitive: false,
);
// A private search target isn't an invitation to send a query to the web.
// Separate tasks such as "search the news, then check this chat" may coexist.
final _ownMaterials = RegExp(
  r'(?:查找|搜索|搜[寻尋]|搜一下|[检檢]索|[找查](?:一下)?|[从從在])[^，。！？,;；!\n]{0,8}'
  r'(?:聊天[记記][录錄]|[会會][话話][记記][录錄]|[对對][话話][记記][录錄]|'
  r'[笔筆][记記](?!(?:本|型)[电電][脑腦]|[软軟][件體])|'
  r'本[书書](?!的?(?:最新)?(?:出版|发行|發行|上市|再版|定价|定價))|'
  r'[书書]中|[书書][内內]|[书書][库庫]中|我的[对對][话話]|我的[会會][话話])|'
  r'\b(?:search|find|look in|check) (?:my |our |the )?(?:chat history|chats?|conversations?|notes?)\b',
  caseSensitive: false,
);
bool onlyPrivateLookup(String intent) =>
    _ownMaterials.hasMatch(intent) && !_publicLookup.hasMatch(intent) &&
    !intent.split(RegExp(r'[，。！？,;；!\n]')).any((part) =>
        !_ownMaterials.hasMatch(part) && _currentNews.hasMatch(part));

bool needsWebEvidence(String intent) =>
    !localOnly(intent) && !onlyPrivateLookup(intent) &&
    (_currentNews.hasMatch(intent) ||
        _publicLookup.hasMatch(intent) && !_searchHelp.hasMatch(intent));

// A public news lookup shouldn't search private chat metadata for a
// second source. Keep mixed questions and tool requests on the usual path.
bool standaloneNewsSearch(String intent) =>
    needsWebEvidence(intent) &&
    RegExp(r'搜[索尋寻]|搜一下|[查找]一下|查查|[联聯上][网網]|请查|請查|\b(?:search|look up|browse)\b',
        caseSensitive: false).hasMatch(intent) &&
    !RegExp(
        r'聊天|[会會][话話]|[对對][话話]|[记記][录錄]|[历歷]史|[书書]架|[书書][库庫]|'
        r'[笔筆][记記](?!(?:本|型)[电電][脑腦]|[软軟][件體])|[标標][签籤]|工具|技能|[图圖]表|可[视視]化|绘制|畫|画|'
        r'\b(?:chats?|conversations?|history|library|notes?|tools?|skills?|charts?|draw)\b',
        caseSensitive: false).hasMatch(intent);

/// Inherit a requirement to verify, never a tool grant or the previous query.
bool retriesPublicLookup(String intent) => RegExp(
    r'^(?:再试一次|再查一下|再试试|重试|查到[了吗沒没]?|再搜一次|再搜搜|再查查|'
    r'try again|retry|did you find (?:it|anything))[\s，,、。！？?!.]*(?:查到[了吗沒没有么嗎]*[？?。]?)?$',
    caseSensitive: false).hasMatch(intent.trim());

bool requestsTool(String id, String intent) {
  final expression = _explicit[id];
  if (expression == null) return true;
  final text = intent.toLowerCase();
  // Conversation tags and book tags have different targets. Asking about
  // a proposed option also does not by itself request a change to the shelf.
  if (id == 'apply_book_tags' &&
      (_isOptionQuestion(text) ||
          (_explicit['manage_chats']!.hasMatch(text) &&
              !RegExp(r'[书書]籍|本[书書]|这本|[书書]架|\bbooks?\b').hasMatch(text)))) {
    return false;
  }
  final match = expression.firstMatch(text);
  if (text == id) return true;
  if (match == null) return false;
  final prefix =
      text.substring(0, match.start).split(RegExp(r'[，。！？,;；!\n]')).last;
  return !_negative.hasMatch(prefix + match.group(0)!);
}

// Keep only the subject of an explicit edit follow-up. Never treat a quote,
// the model's answer, a tool call, or a previous grant as fresh permission.
final _continueEdit = RegExp(
  r'(?:按|用|选|採用|采纳|采用|照|改用|换成|先试).{0,6}(?:第?[一二三四五六七八九十\d]+[种條条个项套步版点]|方案|前者|后者|原来|刚才|上面|这个|那个)|'
  r'(?:就|再|请|帮我|继续|这样|那么|那就|还是|直接).{0,6}(?:修改|调整|保存|改成|改为|重新?命名|归档|合并|新增|删除|移除)|'
  r'^(?:改成|改为|改一下|替换为|加上|换成|归档|取消归档|移除|删掉|重命名)|'
  r'\b(?:use|go with|apply|choose|try) (?:the )?(?:first|second|third|option|latter|former|that|this)|'
  r'\b(?:edit|change|update|archive|rename|remove|delete|move|save) (?:them|it|those|these|that|this)\b',
  caseSensitive: false,
);
final _noEdit = RegExp(
    r'不改|先不|别改|别用|别动|不[做动要]|不[是能]改|只(?:想|是)?(?:解释|讨论|分析|看看|问|列出)|勿|取消操作');
// A question about one of the proposed options can bridge edit turns.
// It never authorizes an edit on the question itself.
final _aboutOption = RegExp(
  r'(?:第[一二三四五六七八九十\d]+[种條条个项套版点]|这[个种套]|两个|哪[个种项]|上面[的这]|你[提给][的出]).{0,6}(?:方案|做法|方式|建议|写法)|'
  r'^(?:那|如果)?(?:前者|后者|方案[一二三四五六七八九十\d]+)(?:呢|会|有|的|能|怎么|是否)|'
  r'\b(?:first|second|third|either|that|this) (?:option|approach|solution)\b',
  caseSensitive: false,
);
bool _isOptionQuestion(String text) =>
    _aboutOption.hasMatch(text) &&
    RegExp(r'会不会|是否|会.{0,15}吗|[？?]$').hasMatch(text);
bool _isEditFollowup(String text) =>
    !_negative.hasMatch(text.toLowerCase()) &&
    !_noEdit.hasMatch(text) &&
    !_isOptionQuestion(text) &&
    !statusOnly(text) &&
    _continueEdit.hasMatch(text);

/// The caller supplies committed, unquoted user instructions on the active
/// branch, most recent first. Stay on a single edit topic. A topic switch or
/// an ambiguous request breaks the chain. Do not recover per-turn material.
String? continuedEditor(String intent, Iterable<String> previous) {
  if (!_isEditFollowup(intent) ||
      _explicit.keys.any((id) => requestsTool(id, intent))) return null;
  const editors = {
    'cleanup_rule',
    'chapter_rule',
    'manage_chats',
    'companion_catalog',
    'bookshelf_organize',
    'apply_book_tags'
  };
  for (final instruction in previous) {
    if (statusOnly(instruction)) return null;
    for (final part in instruction.split(RegExp(r'[。！？!?\n]')).reversed) {
      if (part.trim().isEmpty) continue;
      final matches =
          _explicit.keys.where((id) => requestsTool(id, part)).toList();
      if (matches.isNotEmpty) {
        return matches.length == 1 && editors.contains(matches.single)
            ? matches.single
            : null;
      }
    }
    if (!_isEditFollowup(instruction) && !_aboutOption.hasMatch(instruction))
      break;
  }
  return null;
}

// Match the typed question, never a tool argument or a previous turn. The
// client also needs explicit confirmation of the model, book and physical page.
bool requestsPdfOriginal(String intent, int page, String? cfi) {
  final text = intent.toLowerCase();
  if (!RegExp(
          r'核对|核实|对照|对比|看看|看[一下原图这本第]|查看|检查|识别|校对|辨认|分析|读取|读一|确认|附上|发送|发给|\b(?:see|look|check|verify|compare|inspect|read|attach|use|review|send)\b')
      .hasMatch(text)) return false;
  if (!RegExp(r'原[图圖页頁]|[页頁]面?[截图圖]{1,2}|扫描[图件]|(?:original|page) (?:page |scan )?(?:image|scan)|page screenshot')
          .hasMatch(text) ||
      _negative.hasMatch(text) ||
      RegExp(r'别看|别发|不发|不看|不传|不要|勿|仅文字|只看文字|无需|無需|\d\s*[-–—~～到至、与和,，]\s*(?:第\s*)?\d|多[页頁]|全[书書]|\b(?:all pages|pages|no image)\b')
          .hasMatch(text)) {
    return false;
  }
  final numbers = RegExp(r'(\d+)\s*[页頁]|\bpage\s*#?\s*(\d+)\b')
      .allMatches(text)
      .map((m) => int.tryParse(m[1] ?? m[2]!))
      .toSet();
  if (numbers.isNotEmpty) return numbers.length == 1 && numbers.single == page;
  return !RegExp(
              r'第\s*[^，。！？\n]{1,10}[页頁]|上[一页]|下[一页]|[前后]一?[页頁]|上一[页頁]|下一[页頁]|\b(previous|next)\b')
          .hasMatch(text) &&
      cfi == 'epubcfi(/6/${page * 2})';
}
