import 'dart:convert';
import 'dart:io';

/// Где хранить настройки агентов. Значения — то, что умеет `jsonEncode`;
/// null удаляет запись. Среди них ключи API, ключ доступа к мосту и переменные
/// окружения агентов: в своём хранилище их можно шифровать.
abstract class AgentStore {
  Object? read(String key);
  void write(String key, Object? value);
}

/// Хранит до закрытия приложения.
class MemoryAgentStore implements AgentStore {
  final _data = <String, Object?>{};
  @override
  Object? read(String key) => _data[key];
  @override
  void write(String key, Object? value) => value == null ? _data.remove(key) : _data[key] = value;
}

/// Хранит в файле JSON. Файл не шифруется.
class FileAgentStore extends MemoryAgentStore {
  FileAgentStore(this.file) {
    try {
      final j = jsonDecode(file.readAsStringSync());
      if (j is Map) _data.addAll(j.cast<String, Object?>());
    } on Object {
      // файла ещё нет или он повреждён — начинаем с пустых настроек
    }
  }

  final File file;

  @override
  void write(String key, Object? value) {
    super.write(key, value);
    file.parent.createSync(recursive: true);
    // через временный файл: сбой посреди записи не портит настройки
    File('${file.path}.tmp')
      ..writeAsStringSync(jsonEncode(_data), flush: true)
      ..renameSync(file.path);
  }
}
