import 'package:anx_reader/service/sync/cloud/library_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'model_install.dart';

const localSemanticKey = 'embeddingLocalHybrid';
const localModelKey = 'embeddingLocalModel';

const localBatchKey = 'embeddingLocalBatchSize';
const localBatchSizes = [2, 4, 8, 16];

int localBatchSize(SharedPreferences? prefs) {
  final size = prefs?.get(localBatchKey);
  return size is int && localBatchSizes.contains(size) ? size : 4;
}

Iterable<LocalModel> preferredModels(SharedPreferences prefs) {
  final key = prefs.getString(localModelKey);
  return LocalModel.values.where((m) => m.key == key).followedBy(
        LocalModel.values.where((m) => m.key != key),
      );
}

/// An explicit keyword-only choice survives installing another model.
Future<LocalModel?> selectedLocalModel({ModelInstall? installer}) async {
  final prefs = LibraryWorkspace.open(await SharedPreferences.getInstance());
  if (prefs.getBool(localSemanticKey) == false) return null;
  for (final m in preferredModels(prefs)) {
    if (await (installer ?? ModelInstall.instance).installed(m)) return m;
  }
  return null;
}
