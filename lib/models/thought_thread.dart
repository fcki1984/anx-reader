import 'package:anx_reader/models/book_note.dart';

typedef ThoughtRow = ({BookNote post, int depth, int floor, int reply});

extension ThoughtPosition on ThoughtRow {
  String get number => depth == 0 ? '$floor' : '$floor-$reply';
}

/// Imported or synced data can have detached parents. Keep those posts visible.
class ThoughtThread {
  ThoughtThread(this.posts) {
    for (final n in posts) {
      if (n.thoughtId case final id?) _posts[(n.cfi, id)] = n;
    }
    for (final n in posts) {
      if (n.replyTo == null) continue;
      final parent = _posts[(n.cfi, n.replyTo!)];
      if (parent == null || parent == n) continue;
      _parent[n] = parent;
      (_children[parent] ??= []).add(n);
    }
  }

  /// A CFI may have aliases that resolve to exactly the same range.
  static List<BookNote> atSelection(
          Iterable<BookNote> notes, Set<String> anchors) =>
      notes.where((n) => n.hasThought && anchors.contains(n.cfi)).toList();

  final List<BookNote> posts;
  final _posts = <(String, String), BookNote>{};
  final _parent = <BookNote, BookNote>{};
  final _children = <BookNote, List<BookNote>>{};

  /// The direct parent at this exact passage, even when display depth is capped.
  BookNote? parentOf(BookNote post) => _parent[post];

  List<BookNote> branch(BookNote post) {
    final seen = <BookNote>{};
    final stack = [post];
    while (stack.isNotEmpty) {
      final current = stack.removeLast();
      if (seen.add(current)) {
        stack.addAll(_children[current]?.reversed ?? const []);
      }
    }
    return seen.toList();
  }

  List<BookNote> ancestors(BookNote post) {
    final seen = <BookNote>{};
    BookNote? current = post;
    while (current != null && seen.add(current)) {
      current = _parent[current];
    }
    return seen.toList().reversed.toList();
  }

  static int chronological(BookNote a, BookNote b) {
    final time =
        (a.createTime ?? a.updateTime).compareTo(b.createTime ?? b.updateTime);
    if (time != 0) return time;
    final order = (a.id ?? 0).compareTo(b.id ?? 0);
    return order != 0 ? order : a.type.compareTo(b.type);
  }

  /// Flatten only for display. Deleting or editing still follows the actual
  /// parent links, even when two reply chains are interleaved by time.
  List<ThoughtRow> visible(Set<String> collapsed) {
    final result = <ThoughtRow>[];
    final seen = <BookNote>{};
    final ordered = [...posts]..sort(chronological);
    int floor = 0;
    for (final root in [
      ...ordered.where((n) => !_parent.containsKey(n)),
      ...ordered, // A cycle in an imported discussion has no root.
    ]) {
      if (seen.contains(root)) continue;
      final replies = branch(root).skip(1).toList()..sort(chronological);
      seen.add(root);
      seen.addAll(replies);
      result.add((post: root, depth: 0, floor: ++floor, reply: 0));
      if (collapsed.contains(root.thoughtId)) continue;
      for (final (index, post) in replies.indexed) {
        result.add((post: post, depth: 1, floor: floor, reply: index + 1));
      }
    }
    return result;
  }
}
