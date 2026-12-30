import 'dart:async';

import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/book_player/comic/comic_reading_page.dart';
import 'package:anx_reader/service/comic/online_comic_source.dart';
import 'package:anx_reader/service/comic/online_reading_session.dart';
import 'package:anx_reader/service/sync/cloud/online_connection.dart';
import 'package:flutter/material.dart';

/// Mounted inside the online library's navigator for this visit only.
class OnlineComic extends StatefulWidget {
  const OnlineComic(
      {super.key,
      required this.connection,
      required this.bookKey,
      required this.onClose});
  final OnlineConnection connection;
  final String bookKey;
  final VoidCallback onClose;

  @override
  State<OnlineComic> createState() => OnlineComicState();
}

class OnlineComicState extends State<OnlineComic> {
  OnlineReadingSession? _session;
  OnlineComicSource? _source;
  bool _changed = false, _failed = false, _leaving = false;
  late final _epoch = widget.connection.epoch;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    final connection = widget.connection;
    try {
      final book = await connection
          .run(() => connection.client.lookupBook(widget.bookKey));
      if (!mounted || _leaving || !connection.isCurrent(_epoch)) return;
      if (book == null || book.record.isDeleted) {
        setState(() => _changed = true);
        return;
      }
      final session =
          _session = OnlineReadingSession(connection, book, onChanged: () {
        if (!mounted) return;
        setState(() => _changed = true);
        final route = ModalRoute.of(context);
        if (route != null && route.isActive && !route.isCurrent) {
          Navigator.of(context).popUntil((candidate) => candidate == route);
        }
      });
      final source = await OnlineComicSource.open(session);
      if (mounted && session.active) setState(() => _source = source);
    } catch (_) {
      if (mounted && connection.isCurrent(_epoch)) {
        setState(() => _failed = true);
      }
    }
  }

  Future<void> finish() async {
    await _session?.finish();
  }

  Future<void> _close() async {
    if (_leaving) return;
    _leaving = true;
    final changedBeforeClose = _changed;
    await finish();
    if (!mounted || !widget.connection.isCurrent(_epoch)) return;
    if (_changed && !changedBeforeClose) {
      _leaving = false; // Show a conflict reported by the final page save.
      return;
    }
    widget.onClose();
  }

  @override
  void dispose() {
    unawaited(finish());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final source = _source;
    if (source != null && !_changed) {
      final initial = source.initial;
      return ComicReadingPage.online(
          pages: source,
          options: source.options,
          title: source.session.book.record.title,
          onClose: _close,
          initialPage: initial.page,
          initialFraction: initial.fraction,
          onOnlineProgress: source.displayed);
    }
    final l = L10n.of(context);
    return Scaffold(
        appBar: AppBar(leading: BackButton(onPressed: _close)),
        body: Center(
            child: _changed || _failed
                ? Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                        _changed ? l.onlineReadingChanged : l.comicOpenError))
                : const CircularProgressIndicator()));
  }
}

class OnlineComicDefaults extends StatefulWidget {
  const OnlineComicDefaults({super.key, required this.connection});
  final OnlineConnection connection;
  @override
  State<OnlineComicDefaults> createState() => _OnlineComicDefaultsState();
}

class _OnlineComicDefaultsState extends State<OnlineComicDefaults> {
  late final _options = OnlineComicOptions.load(widget.connection);
  @override
  Widget build(BuildContext context) => FutureBuilder<OnlineComicOptions>(
      future: _options,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Text(L10n.of(context).onlineReadingChanged);
        }
        if (!snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        return Material(
            type: MaterialType.transparency,
            child: SingleChildScrollView(
                child: ComicSettings(options: snapshot.data!, defaults: true)));
      });
}
