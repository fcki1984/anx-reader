import 'dart:async';
import 'dart:math';

import 'package:anx_reader/service/book_index/local_encoder.dart';
import 'package:anx_reader/service/book_index/local_index.dart';
import 'package:anx_reader/service/book_index/local_model_settings.dart';
import 'package:anx_reader/service/book_index/model_install.dart';
import 'package:flutter/foundation.dart';

/// Ranks only the caller's authorized tools. Selection grants no permissions.
class ToolSearch {
  static final _shared = ToolSearch(
    model: () async => LocalIndex.instance.busy ? null : selectedLocalModel(),
    open: (model) async =>
        LocalEncoder(model, await ModelInstall.instance.directory(model)),
  );

  static Future<List<String>> select(
    String query,
    Map<String, String> descriptions, {
    int limit = 5,
  }) =>
      _shared.rank(query, descriptions, limit: limit);

  @visibleForTesting
  ToolSearch({
    required this.model,
    required this.open,
    this.timeout = const Duration(milliseconds: 350),
  });

  final Future<LocalModel?> Function() model;
  final Future<LocalEncoder> Function(LocalModel) open;
  final Duration timeout;
  LocalEncoder? _worker;
  Timer? _idle;
  bool _busy = false;
  LocalModel? _cachedModel;
  final _vectors = <String, List<double>>{};

  // Short bilingual descriptions also give the Chinese encoder useful text
  // when the registry supplies English instructions.
  static const _aliases = {
    'calculator': '计算 算术 算一下 加减乘除 calculate arithmetic',
    'current_time': '现在几点 今天几号 当前时间 今天星期 日期 current date clock',
    'create_book_note': '记笔记 写笔记 新建笔记 保存笔记 记下来 記筆記 take a note save a note',
    'book_content_search':
        '书中 原文 原话 书内 出处 引文 全文 检索 书里 原句 引用 書中 passage quote excerpts',
    'bookshelf_lookup': '书架 藏书 书库 找书 書架 bookshelf library shelf',
    'bookshelf_organize': '整理书架 分组 分类 归类 整理書架 organize group rearrange',
    'notes_search':
        '笔记 划线 画线 标注 摘录 批注 想法 讨论 筆記 劃線 討論 整理笔记 本书笔记 notes highlight highlighted highlights annotations underline underlined',
    'reading_history':
        '阅读时长 阅读统计 阅读记录 阅读历史 读了多久 阅读时间 读了多长 看了多久 閱讀紀錄 reading history statistics sessions',
    'current_reading_metadata': '书名 作者 阅读进度 读到哪 進度 author title progress',
    'current_book_toc': '目录 目錄 章节列表 大纲 table of contents toc',
    'current_chapter_content': '本章 这章 这一章 当前章节 本页 這一章 current chapter page',
    'chapter_content_by_href': '指定章节 其他章节 上一章 下一章 specific chapter href',
    'tags_list': '标签 標籤 tags',
    'books_tags_list': '书籍标签 书的标签 tagged books',
  };

  // No semantic score or incidental word in a description can enable these.
  static final _explicit = {
    'apply_book_tags': RegExp(
      r'(?:打|加|新增|添加|改|修改|移除|删除|刪除|貼|贴|设置|設定).{0,8}[标標][签籤]|'
      r'\b(?:tag|untag) (?:these |this |the |my )?books?\b|\b(?:apply|add|edit|remove|delete|change)\b.{0,30}\btags?\b',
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
    'web_search': RegExp(
      r'(?:搜索|搜尋|搜寻|查找|检索|檢索)[网網][页頁]|'
      r'(?<![互物])(?:联网|聯網)(?:$|[，,。]|查|搜|找|检索|核实|验证|看|获取|帮我|查詢|搜尋)|上网(?:查|搜|找)|网上(?:查|搜|找)|查(?:一下|找|阅)?资料|外部(?:资料|来源)|书外资料|(?:最新|近期)(?:研究|新闻|报道|消息|数据|论文)|官网|'
      r'\b(?:web search|(?:search|browse|check) (?:the )?(?:web|internet)|(?:search|look up|find|check).{0,24}online|external sources?|latest (?:research|news|reports|data))\b',
    ),
  };
  static final _localOnly = RegExp(
    r'(?:书中|书内|本书|本地|离线).{0,6}查(?:一下|找|阅)?资料|'
    r'(?:只|仅|僅)(?:用|使用|在|查|限于|限於|根据|根據|参考|參考)?(?:本[书書]|[书書][中内內]|[这這]本[书書]|本地)|'
    r'(?:勿|別|别|不|無需)(?:[联聯][网網]|上[网網]|搜索[网網][页頁]|搜尋網頁)|[离離][线線]|'
    r'\b(?:only (?:use |search |in )?(?:this|the) book|(?:this|the) book only)\b',
  );
  static final _quotes = RegExp(
    r'「[^」]*(?:」|$)|“[^”]*(?:”|$)|"[^"]*(?:"|$)|『[^』]*(?:』|$)|'
    r"‘[^’]*(?:’|$)|(?<![a-z])'[^']*(?:'|$)|`[^`]*(?:`|$)",
  );

  static final _negative = RegExp(
    r'不要|无需|不必|不用|禁止|别帮|别再|不(?:要|许)?(?:联网|上网|记录|记住)|别(?:联网|上网|记住|修改|删除)|只用本书|'
    r"\b(?:do not|don't|never|without|offline|no web|no internet)\b",
  );
  static final _noWeb = RegExp(
    r'(?:不(?:要|必|用|許|许)|无需|無需|禁止|别|別|勿).{0,8}(?:[联聯上][网網]|[网網][页頁路]|外部|搜索|搜尋|查[资資]料)|'
    r"\b(?:(?:do not|don't|never|without).{0,32}(?:web|internet|online|search|browse)|offline|no web|no internet)\b",
  );
  static bool forbidsWeb(String query) =>
      _noWeb.hasMatch(query.toLowerCase()) ||
      _localOnly.hasMatch(query.toLowerCase());

  static final _chapterTitles = RegExp(
      r'[章回卷篇节節](?:的?(?:叫什[么麼]|[标標][题題]|名)|有哪[些几幾])|共[几幾]章|'
      r'\b(?:chapter titles?|(?:title|name) of (?:the )?chapter|chapter \d+.{0,12}(?:called|title[d]?)|how many chapters)\b',
      caseSensitive: false);

  static bool asksForContents(String query) =>
      _chapterTitles.hasMatch(query) ||
      RegExp(r'目[录錄]|\b(?:toc|table of contents)\b', caseSensitive: false)
          .hasMatch(query);

  static final _direct = {
    'calculator': RegExp(r'\d\s*[+*/×÷^−-]\s*\d'),
    'current_time': RegExp(r'当前时间|现在时间|\b(?:date|time) (?:is it|today|now)\b'),
    'current_chapter_content':
        RegExp(r'这一章|這一章|\b(?:the current|this) chapter\b'),
    'reading_history': RegExp(
        r'\b(?:reading (?:time|history)|(?:hours|minutes).{0,32}(?:read|novels|books))\b'),
    'current_book_toc': _chapterTitles,
    'chapter_content_by_href':
        RegExp(r'第[零一二三四五六七八九十百千两\d]+[章节回]|\bchapter \d+\b'),
  };
  static final _words = RegExp(r'[a-z]{2,}|[\u3400-\u9fff]{2,}');
  static final _stop = ('the of my to me an it for and with what how in on '
          'you can is or this that by from as are at do be use read user book books '
          'current reading get find local search list show give please about only '
          'when return content time date chapter save create take summarize '
          '本书 章节 当前 阅读 今天 书的 这本 一下 了多 一章 时间 这一 這一')
      .split(' ')
      .toSet();

  static Iterable<String> _tokens(String text) sync* {
    for (final m in _words.allMatches(text)) {
      final word = m[0]!;
      if (word.codeUnitAt(0) < 128) {
        if (!_stop.contains(word)) yield word;
      } else {
        for (var i = 0; i + 1 < word.length; i++) {
          final token = word.substring(i, i + 2);
          if (!_stop.contains(token)) yield token;
        }
      }
    }
  }

  static Map<String, double> _bm25(String query, Map<String, String> docs) {
    final terms = _tokens(query).toSet();
    final frequency = <String, Map<String, int>>{};
    final lengths = <String, int>{};
    var total = 0;
    for (final entry in docs.entries) {
      final tokens = _tokens(entry.value).toList();
      lengths[entry.key] = tokens.length;
      total += tokens.length;
      for (final term in tokens.where(terms.contains)) {
        (frequency[term] ??= {})
            .update(entry.key, (n) => n + 1, ifAbsent: () => 1);
      }
    }
    final scores = <String, double>{};
    for (final hits in frequency.values) {
      final idf = log((docs.length + 1) / (hits.length + .5));
      for (final MapEntry(key: id, value: tf) in hits.entries) {
        final length = lengths[id]! * docs.length / total;
        final score = idf * tf * 2.2 / (tf + 1.2 * (.25 + .75 * length));
        scores[id] = (scores[id] ?? 0) + score;
      }
    }
    return scores;
  }

  @visibleForTesting
  Future<List<String>> rank(String text, Map<String, String> descriptions,
      {int limit = 5}) async {
    if (limit <= 0 || text.trim().isEmpty || descriptions.isEmpty) return [];
    final query =
        String.fromCharCodes(text.trim().runes.take(512)).toLowerCase();
    final docs = <String, String>{};
    final direct = <String>{};
    for (final MapEntry(key: id, value: description) in descriptions.entries) {
      final explicit = _explicit[id];
      if (explicit != null) {
        // A trailing restriction still applies beyond the ranking window.
        // Quoted examples cannot grant web or conversation access.
        final web = id == 'web_search';
        final management = id == 'manage_chats';
        final request = web || management || id == 'apply_book_tags'
            ? query.replaceAll(_quotes, web ? '\n' : ' ')
            : query;
        final match = explicit.firstMatch(request);
        if (match == null) continue;
        final scope =
            web ? text.toLowerCase() : request.substring(0, match.end);
        if (_negative.hasMatch(scope) || (web && _localOnly.hasMatch(scope))) {
          continue;
        }
        direct.add(id);
        continue;
      }
      final short =
          String.fromCharCodes(description.runes.take(200)).toLowerCase();
      docs[id] = '${_aliases[id] ?? ''} ${id.replaceAll('_', ' ')} $short';
      if (query == id || (_direct[id]?.hasMatch(query) ?? false)) {
        direct.add(id);
      }
    }
    final scores = _bm25(query, docs);
    for (final id in direct) {
      scores[id] =
          _explicit.containsKey(id) ? double.infinity : (scores[id] ?? 0) + 3;
    }
    if (docs.isNotEmpty && !_busy && direct.length < limit) {
      final semantic = await _similarity(query, docs)
          .timeout(timeout, onTimeout: () => <String, double>{});
      for (final entry in semantic.entries) {
        scores[entry.key] = (scores[entry.key] ?? 0) + entry.value;
      }
    }
    // Keep the independent permissions. A catalog lookup does not need
    // book assignments, and a book lookup doesn't need the whole catalog.
    if (RegExp(r'[标標][签籤]|\btags?\b|\btagged\b').hasMatch(query)) {
      final books = RegExp(r'[书書]|\bbooks?\b|\btagged\b').hasMatch(query);
      if (!books ||
          !RegExp(r'(?:所有|全部)[标標][签籤]|\ball tags\b').hasMatch(query)) {
        scores.remove(books ? 'tags_list' : 'books_tags_list');
      }
    }
    final ids = scores.keys.toList()
      ..sort((a, b) {
        final comparison = scores[b]!.compareTo(scores[a]!);
        return comparison != 0 ? comparison : a.compareTo(b);
      });
    return ids.take(limit).toList();
  }

  // The caller can time out while the first batch warms up. Keep the lock
  // until that batch ends so rapid requests never spawn competing workers.
  Future<Map<String, double>> _similarity(
      String query, Map<String, String> docs) async {
    _busy = true;
    _idle?.cancel();
    try {
      final selected = await model();
      if (selected != _cachedModel) {
        close();
        _cachedModel = selected;
      }
      if (selected == null ||
          // The Chinese BGE model often ranks unrelated English queries highly.
          (selected == LocalModel.bge &&
              !RegExp(r'[\u3400-\u9fff]').hasMatch(query))) {
        return {};
      }
      final worker = _worker ??= await open(selected);
      final active = docs.values.toSet();
      // Discovery ranks a subset. Keep other tools warm for the next turn,
      // but never include the cache itself in the candidate list.
      if (_vectors.length + active.length > 64) {
        _vectors.removeWhere((doc, _) => !active.contains(doc));
      }
      final missing =
          active.where((doc) => !_vectors.containsKey(doc)).toList();
      if (missing.isNotEmpty) {
        final values = await worker.encode(missing);
        _vectors.addAll(Map.fromIterables(missing, values));
      }
      final probe = (await worker.encode([query], query: true)).single;
      final similarities = <String, double>{};
      for (final entry in docs.entries) {
        final vector = _vectors[entry.value]!;
        var dot = 0.0;
        for (var i = 0; i < vector.length; i++) {
          dot += vector[i] * probe[i];
        }
        similarities[entry.key] = dot;
      }
      // E5 scores cluster much closer to 1 than BGE scores. Require a
      // distinct lead over the local baseline for a semantic-only match.
      final mean = similarities.values.reduce((a, b) => a + b) / docs.length;
      final e5 = selected == LocalModel.e5;
      final floor = docs.length == 1
          ? (e5 ? .9 : .65)
          : max(e5 ? .86 : .50, mean + (e5 ? .023 : .105));
      final best = similarities.values.reduce(max);
      return {
        for (final entry in similarities.entries)
          if (entry.value >= floor && entry.value == best)
            entry.key: 1 + (entry.value - floor) * (e5 ? 20 : 6),
      };
    } catch (_) {
      close();
      return {};
    } finally {
      _busy = false;
      if (_worker != null) _idle = Timer(const Duration(seconds: 30), _release);
    }
  }

  void _release() {
    _worker?.close();
    _worker = null;
  }

  @visibleForTesting
  void close() {
    _idle?.cancel();
    _release();
    _vectors.clear();
  }
}
