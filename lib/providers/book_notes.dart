import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/dao/book_note.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_player/pdf/pdf_locator.dart';
import 'package:anx_reader/models/book_note.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/providers/bookmark.dart';
import 'package:flutter/material.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

part 'book_notes.g.dart';

@riverpod
class BookNotesController extends _$BookNotesController {
  NotesContentFilter _contentFilter = NotesContentFilter.all;

  NotesContentFilter get contentFilter => _contentFilter;

  bool get hasActiveFilters {
    final current = state.valueOrNull;
    if (current == null) return false;
    final defaults = NoteFilterDefaults.initialTypeColorSelection();
    return !current.showBookmarks ||
        current.enabledTypeColors.length != defaults.length ||
        !current.enabledTypeColors.containsAll(defaults);
  }

  void setContentFilter(NotesContentFilter filter) {
    final current = state.valueOrNull;
    if (current == null || _contentFilter == filter) return;
    _contentFilter = filter;
    _emit(_recomputeVisible(current));
  }

  NotesSortMode _viewSortFromPrefs() {
    final prefs = Prefs();
    return NotesSortMode(
      field: prefs.notesViewSortFieldPref,
      direction: prefs.notesViewSortDirectionPref,
    );
  }

  NotesSortMode _exportSortFromPrefs() {
    final prefs = Prefs();
    return NotesSortMode(
      field: prefs.notesExportSortFieldPref,
      direction: prefs.notesExportSortDirectionPref,
    );
  }

  void _persistViewSort(NotesSortMode mode) {
    final prefs = Prefs();
    prefs.notesViewSortFieldPref = mode.field;
    prefs.notesViewSortDirectionPref = mode.direction;
  }

  void _persistExportSort(NotesSortMode mode) {
    final prefs = Prefs();
    prefs.notesExportSortFieldPref = mode.field;
    prefs.notesExportSortDirectionPref = mode.direction;
  }

  // The by-book pane receives a new Book object after every library query.
  // Carry its controls only into the replacement view of the same edition.
  BookNotesState? _initialView;

  void continueViewFrom(BookNotesController source) {
    final previous = source.state.valueOrNull;
    if (previous == null ||
        previous.book.id != book.id ||
        previous.book.filePath != book.filePath ||
        previous.book.md5 != book.md5 ||
        state.hasValue) {
      return;
    }
    _initialView = previous;
    _contentFilter = source.contentFilter;
  }

  int _readRevision = 0;

  @override
  Future<BookNotesState> build(Book book) => _load(book, ++_readRevision);

  Future<BookNotesState> _load(Book book, int revision) async {
    final notes = await bookNoteDao.selectBookNotesByBookId(book.id,
        includeThoughts: true);
    // The reader can change filters or selection while the query is pending.
    // A superseded query must not consume the next pane's initial settings.
    final previous = state.valueOrNull ?? _initialView;
    if (revision == _readRevision) _initialView = null;
    return _createState(book: book, notes: notes, previous: previous);
  }

  Future<void> refresh() async {
    final revision = ++_readRevision;
    final result = await AsyncValue.guard(() => _load(book, revision));
    if (revision == _readRevision) state = result;
  }

  void toggleSelection(BookNote note) {
    final current = state.valueOrNull;
    if (current == null || note.id == null) {
      return;
    }
    final updatedSelection = Set<int>.from(current.selectedNoteIds);
    if (updatedSelection.contains(note.id)) {
      updatedSelection.remove(note.id);
    } else {
      updatedSelection.add(note.id!);
    }
    _emit(
      current.copyWith(
        selectedNoteIds: updatedSelection,
      ),
    );
  }

  void clearSelection() {
    final current = state.valueOrNull;
    if (current == null) return;
    if (current.selectedNoteIds.isEmpty) return;
    _emit(
      current.copyWith(
        selectedNoteIds: {},
      ),
    );
  }

  void selectAllVisible() {
    final current = state.valueOrNull;
    if (current == null) return;
    final ids = current.visibleNotes
        .where((note) => note.id != null)
        .map((note) => note.id!)
        .toSet();
    _emit(
      current.copyWith(selectedNoteIds: ids),
    );
  }

  void toggleShowBookmarks() {
    final current = state.valueOrNull;
    if (current == null) return;
    _emit(_recomputeVisible(
        current.copyWith(showBookmarks: !current.showBookmarks)));
  }

  void toggleTypeColors(String type) {
    final current = state.valueOrNull;
    if (current == null) return;
    final updated = Set<String>.from(current.enabledTypeColors);
    for (final color in notesColors) {
      final key = _filterKey(type, color);
      if (updated.contains(key)) {
        updated.remove(key);
      } else {
        updated.add(key);
      }
    }
    _emit(
      _recomputeVisible(
        current.copyWith(enabledTypeColors: updated),
      ),
    );
  }

  void toggleTypeColor(String type, String color) {
    final current = state.valueOrNull;
    if (current == null) return;
    final updated = Set<String>.from(current.enabledTypeColors);
    final key = _filterKey(type, color);
    if (updated.contains(key)) {
      updated.remove(key);
    } else {
      updated.add(key);
    }
    _emit(
      _recomputeVisible(
        current.copyWith(enabledTypeColors: updated),
      ),
    );
  }

  void resetFilters() {
    final current = state.valueOrNull;
    if (current == null) return;
    _contentFilter = NotesContentFilter.all;
    final defaults = NoteFilterDefaults.initialTypeColorSelection();
    _emit(
      _recomputeVisible(
        current.copyWith(
          enabledTypeColors: defaults,
          showBookmarks: true,
        ),
      ),
    );
  }

  void toggleViewSort(NotesSortField field) {
    final current = state.valueOrNull;
    if (current == null) return;
    final newMode = current.viewSortMode.field == field
        ? current.viewSortMode.toggleDirection()
        : NotesSortMode(
            field: field,
            direction: field == NotesSortField.cfi
                ? SortDirection.asc
                : SortDirection.desc);
    _persistViewSort(newMode);
    _emit(_recomputeVisible(current.copyWith(viewSortMode: newMode)));
  }

  void setExportSortField(NotesSortField field) {
    final current = state.valueOrNull;
    if (current == null) return;
    final newMode = current.exportSortMode.copyWith(field: field);
    _persistExportSort(newMode);
    _emit(
      current.copyWith(exportSortMode: newMode),
    );
  }

  void toggleExportSortDirection() {
    final current = state.valueOrNull;
    if (current == null) return;
    final updated = current.exportSortMode.toggleDirection();
    _persistExportSort(updated);
    _emit(
      current.copyWith(
        exportSortMode: updated,
      ),
    );
  }

  Future<void> updateNote(BookNote note) async {
    final current = state.valueOrNull;
    if (current == null) return;
    await bookNoteDao.updateBookNoteById(note);
    // await Sync().syncData(
    //   SyncDirection.upload,
    //   null,
    //   trigger: SyncTrigger.manual,
    // );
    await refresh();
  }

  Future<void> deleteNotes(List<BookNote> notesToDelete) async {
    if (notesToDelete.isEmpty) {
      return;
    }
    await bookNoteDao.deleteSelected(notesToDelete);

    ref.read(BookmarkProvider(book.id).notifier).refreshBookmarks();

    await refresh();
  }

  List<BookNote> notesForExport({
    required bool selectedOnly,
    List<BookNote>? custom,
  }) {
    final current = state.valueOrNull;
    if (current == null) {
      return const [];
    }
    final baseList =
        custom ?? (selectedOnly ? current.selectedNotes : current.allNotes);
    return _sortNotes(baseList, current.exportSortMode);
  }

  BookNotesState _recomputeVisible(BookNotesState current) => _createState(
      book: current.book, notes: current.allNotes, previous: current);

  BookNotesState _createState({
    required Book book,
    required List<BookNote> notes,
    required BookNotesState? previous,
  }) {
    final enabledTypeColors = previous?.enabledTypeColors ??
        NoteFilterDefaults.initialTypeColorSelection();
    final showBookmarks = previous?.showBookmarks ?? true;
    final viewSort = previous?.viewSortMode ?? _viewSortFromPrefs();
    final exportSort = previous?.exportSortMode ?? _exportSortFromPrefs();
    final visible = _filterAndSort(
      notes,
      enabledTypeColors,
      showBookmarks,
      viewSort,
      _contentFilter,
    );
    final selected = previous?.selectedNoteIds ?? const <int>{};
    return BookNotesState(
      book: book,
      allNotes: notes,
      visibleNotes: visible,
      viewSortMode: viewSort,
      exportSortMode: exportSort,
      showBookmarks: showBookmarks,
      enabledTypeColors: enabledTypeColors,
      // A recolored mark may still exist but no longer be visible. Never
      // include a hidden row in a later bulk delete or export.
      selectedNoteIds: {
        if (selected.isNotEmpty)
          for (final note in visible)
            if (selected.contains(note.id)) note.id!,
      },
    );
  }

  void _emit(BookNotesState newState) {
    state = AsyncValue.data(newState);
  }
}

String _filterKey(String type, String color) => '$type#${color.toUpperCase()}';

List<BookNote> _filterAndSort(
  List<BookNote> notes,
  Set<String> enabledTypeColors,
  bool showBookmarks,
  NotesSortMode sortMode,
  NotesContentFilter contentFilter,
) {
  final filtered = <BookNote>[];
  final first = <String, BookNote>{};
  final lastActivity = <String, DateTime>{};
  for (final note in notes) {
    if (note.isThought) {
      if (contentFilter == NotesContentFilter.annotations) continue;
      if (note.cfi.isEmpty) {
        filtered.add(note);
        continue;
      }
      final previous = first[note.cfi];
      if (previous == null ||
          (previous.isAiThought && !note.isAiThought) ||
          (previous.isAiThought == note.isAiThought &&
              (note.id ?? 0) < (previous.id ?? 0))) {
        first[note.cfi] = note;
      }
      if (lastActivity[note.cfi]?.isAfter(note.updateTime) != true) {
        lastActivity[note.cfi] = note.updateTime;
      }
      continue;
    }
    if (contentFilter == NotesContentFilter.comments) continue;
    if (note.type == 'bookmark') {
      if (showBookmarks) {
        filtered.add(note);
      }
      continue;
    }

    final match = notesType
        .firstWhere(
          (option) => option.type == note.type,
          orElse: () => const NoteTypeOption(type: '', icon: Icons.bookmark),
        )
        .type;

    if (match.isEmpty) {
      continue;
    }

    final key = _filterKey(note.type, note.color);
    if (enabledTypeColors.contains(key)) {
      filtered.add(note);
    }
  }

  filtered.addAll(first.values);
  return _sortNotes(filtered, sortMode, activity: lastActivity);
}

List<BookNote> _sortNotes(List<BookNote> notes, NotesSortMode mode,
    {Map<String, DateTime>? activity}) {
  DateTime? timestamp(BookNote n) => activity == null
      ? n.createTime
      : (n.isThought ? activity[n.cfi] : null) ?? n.updateTime;
  final sorted = List<BookNote>.from(notes);
  sorted.sort((a, b) {
    int comparison;
    if (mode.field == NotesSortField.createdTime) {
      comparison = _compareDate(timestamp(a), timestamp(b));
    } else {
      comparison = _compareCfi(a.cfi, b.cfi);
    }

    if (comparison == 0) comparison = (a.id ?? 0).compareTo(b.id ?? 0);
    if (mode.direction == SortDirection.asc) {
      return comparison;
    }
    return -comparison;
  });
  return sorted;
}

int _compareDate(DateTime? a, DateTime? b) {
  final aTime = a ?? DateTime.fromMillisecondsSinceEpoch(0);
  final bTime = b ?? DateTime.fromMillisecondsSinceEpoch(0);
  return aTime.compareTo(bTime);
}

int _compareCfi(String a, String b) {
  if (PdfLocator.isPdfSpecificLocation(a) ||
      PdfLocator.isPdfSpecificLocation(b)) {
    final pdfCmp = PdfLocator.compareReadingOrder(a, b);
    if (pdfCmp != null) return pdfCmp;
  }

  List<String> replace(String str) {
    return str
        .replaceAll('epubcfi(/', '')
        .replaceAll(')', '')
        .replaceAll(',', '')
        .split('/');
  }

  final componentsA = replace(a);
  final componentsB = replace(b);

  for (int i = 0; i < componentsA.length && i < componentsB.length; i++) {
    final compA = componentsA[i];
    final compB = componentsB[i];

    if (compA.isEmpty || compB.isEmpty) {
      continue;
    }
    if (compA != compB) {
      if (compA.contains(':') && compB.contains(':')) {
        final locA = int.tryParse(compA.split(':')[1]) ?? 0;
        final locB = int.tryParse(compB.split(':')[1]) ?? 0;
        return locA.compareTo(locB);
      } else {
        final numA = int.tryParse(compA.replaceAll('!', '')) ?? 0;
        final numB = int.tryParse(compB.replaceAll('!', '')) ?? 0;
        return numA.compareTo(numB);
      }
    }
  }

  return componentsA.length.compareTo(componentsB.length);
}
