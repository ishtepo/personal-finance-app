import 'dart:math';
import 'dart:typed_data';

import 'package:excel/excel.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

void main() => runApp(const App());

class App extends StatelessWidget {
  const App({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Мои финансы',
        theme: ThemeData(colorSchemeSeed: Colors.teal, useMaterial3: true),
        home: const Home(),
      );
}

String utcNow() => DateTime.now().toUtc().toIso8601String();

String makeSyncKey() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}

DateTime? parseTimestamp(Object? value) {
  if (value == null) return null;
  return DateTime.tryParse(value.toString().trim())?.toUtc();
}

class Store {
  Database? _database;

  Future<Database> get db async {
    if (_database != null) return _database!;
    final dir = await getApplicationDocumentsDirectory();
    _database = await openDatabase(
      p.join(dir.path, 'ledger.sqlite'),
      version: 5,
      onCreate: (d, _) async {
        await d.execute("CREATE TABLE entries(id INTEGER PRIMARY KEY AUTOINCREMENT,kind TEXT NOT NULL,date TEXT NOT NULL,account TEXT NOT NULL DEFAULT '',cash_type TEXT NOT NULL DEFAULT '',group_name TEXT NOT NULL DEFAULT '',category TEXT NOT NULL,counterparty TEXT NOT NULL DEFAULT '',tags TEXT NOT NULL DEFAULT '',note TEXT NOT NULL DEFAULT '',amount INTEGER NOT NULL,updated_at TEXT NOT NULL DEFAULT '',is_deleted INTEGER NOT NULL DEFAULT 0,sync_key TEXT NOT NULL DEFAULT '')");
        await d.execute("CREATE TABLE refs(id INTEGER PRIMARY KEY AUTOINCREMENT,kind TEXT NOT NULL,name TEXT NOT NULL,active INTEGER NOT NULL DEFAULT 1,UNIQUE(kind,name))");
        await d.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_entries_sync_key ON entries(sync_key) WHERE sync_key != \'\'');
      },
      onUpgrade: (d, oldVersion, newVersion) async {
        final info = await d.rawQuery('PRAGMA table_info(entries)');
        final columns = info.map((r) => r['name'] as String).toSet();
        Future<void> addColumn(String name, String definition) async {
          if (!columns.contains(name)) await d.execute('ALTER TABLE entries ADD COLUMN $definition');
        }

        await addColumn('account', "account TEXT NOT NULL DEFAULT ''");
        await addColumn('cash_type', "cash_type TEXT NOT NULL DEFAULT ''");
        await addColumn('group_name', "group_name TEXT NOT NULL DEFAULT ''");
        await addColumn('counterparty', "counterparty TEXT NOT NULL DEFAULT ''");
        await addColumn('tags', "tags TEXT NOT NULL DEFAULT ''");
        await addColumn('updated_at', "updated_at TEXT NOT NULL DEFAULT ''");
        await addColumn('is_deleted', 'is_deleted INTEGER NOT NULL DEFAULT 0');
        await addColumn('sync_key', "sync_key TEXT NOT NULL DEFAULT ''");
        await d.execute("UPDATE entries SET updated_at = datetime('now') WHERE updated_at = ''");
        final oldRows = await d.query('entries', columns: ['id'], where: "sync_key = '' OR sync_key IS NULL");
        for (final row in oldRows) {
          await d.update('entries', {'sync_key': makeSyncKey()}, where: 'id=?', whereArgs: [row['id']]);
        }
        await d.execute('CREATE UNIQUE INDEX IF NOT EXISTS idx_entries_sync_key ON entries(sync_key) WHERE sync_key != \'\'');
        await d.execute("CREATE TABLE IF NOT EXISTS refs(id INTEGER PRIMARY KEY AUTOINCREMENT,kind TEXT NOT NULL,name TEXT NOT NULL,active INTEGER NOT NULL DEFAULT 1,UNIQUE(kind,name))");
      },
    );
    return _database!;
  }

  Future<List<Map<String, Object?>>> entries({bool includeDeleted = false}) async =>
      (await (await db).query('entries', where: includeDeleted ? null : 'is_deleted=0', orderBy: 'date DESC,id DESC')).cast<Map<String, Object?>>();

  Future<List<String>> values(String kind) async =>
      (await (await db).query('refs', columns: ['name'], where: 'kind=? AND active=1', whereArgs: [kind], orderBy: 'name'))
          .map((r) => r['name'] as String).toList();

  Future<List<Map<String, Object?>>> refs(String kind) async =>
      (await (await db).query('refs', where: 'kind=?', whereArgs: [kind], orderBy: 'name')).cast<Map<String, Object?>>();

  Future<void> putRef(String kind, String name, {int? id}) async {
    final database = await db;
    if (id == null) {
      await database.insert('refs', {'kind': kind, 'name': name, 'active': 1}, conflictAlgorithm: ConflictAlgorithm.ignore);
    } else {
      await database.update('refs', {'name': name}, where: 'id=?', whereArgs: [id]);
    }
  }

  Future<void> deactivate(int id) async => (await db).update('refs', {'active': 0}, where: 'id=?', whereArgs: [id]);

  Future<void> addEntry(Map<String, Object?> values) async {
    final data = Map<String, Object?>.from(values);
    data['updated_at'] = utcNow();
    data['is_deleted'] = 0;
    data['sync_key'] = (data['sync_key'] as String?)?.isNotEmpty == true ? data['sync_key'] : makeSyncKey();
    await (await db).insert('entries', data);
  }

  Future<void> updateEntry(int id, Map<String, Object?> values) async {
    final data = Map<String, Object?>.from(values)..['updated_at'] = utcNow();
    await (await db).update('entries', data, where: 'id=?', whereArgs: [id]);
  }

  Future<void> deleteEntry(int id) async => (await db).update(
        'entries',
        {'is_deleted': 1, 'updated_at': utcNow()},
        where: 'id=?',
        whereArgs: [id],
      );

  // Legacy workbook import: add exact-new rows only; never overwrite app records.
  Future<int> importLegacyEntries(List<Map<String, Object?>> rows) async {
    final database = await db;
    var inserted = 0;
    await database.transaction((txn) async {
      for (final row in rows) {
        final matches = await txn.query(
          'entries',
          columns: ['id'],
          where: 'kind=? AND date=? AND account=? AND cash_type=? AND group_name=? AND category=? AND counterparty=? AND tags=? AND note=? AND amount=? AND is_deleted=0',
          whereArgs: [row['kind'], row['date'], row['account'] ?? '', row['cash_type'] ?? '', row['group_name'] ?? '', row['category'] ?? '', row['counterparty'] ?? '', row['tags'] ?? '', row['note'] ?? '', row['amount']],
          limit: 1,
        );
        if (matches.isEmpty) {
          final data = Map<String, Object?>.from(row)
            ..['updated_at'] = utcNow()
            ..['is_deleted'] = 0
            ..['sync_key'] = makeSyncKey();
          await txn.insert('entries', data);
          inserted++;
        }
      }
    });
    return inserted;
  }

  // New workbook import: stable sync_key links copies even when their SQLite IDs differ.
  // A row is applied only when its timestamp is newer; deleted rows are tombstones.
  Future<Map<String, int>> syncEntries(List<Map<String, Object?>> rows) async {
    final database = await db;
    var inserted = 0;
    var updated = 0;
    var skipped = 0;
    await database.transaction((txn) async {
      for (final incoming in rows) {
        final key = (incoming['sync_key'] ?? '').toString().trim();
        final incomingTime = parseTimestamp(incoming['updated_at']);
        if (key.isEmpty || incomingTime == null) { skipped++; continue; }

        final found = await txn.query('entries', where: 'sync_key=?', whereArgs: [key], limit: 1);
        if (found.isEmpty) {
          final data = Map<String, Object?>.from(incoming)
            ..remove('id')
            ..['sync_key'] = key
            ..['updated_at'] = incomingTime.toIso8601String()
            ..['is_deleted'] = (incoming['is_deleted'] as int? ?? 0) == 1 ? 1 : 0;
          await txn.insert('entries', data);
          inserted++;
          continue;
        }

        final current = found.first;
        final currentTime = parseTimestamp(current['updated_at']);
        if (currentTime == null || incomingTime.isAfter(currentTime)) {
          final data = Map<String, Object?>.from(incoming)
            ..remove('id')
            ..remove('sync_key')
            ..['updated_at'] = incomingTime.toIso8601String()
            ..['is_deleted'] = (incoming['is_deleted'] as int? ?? 0) == 1 ? 1 : 0;
          await txn.update('entries', data, where: 'id=?', whereArgs: [current['id']]);
          updated++;
        } else {
          skipped++;
        }
      }
    });
    return {'inserted': inserted, 'updated': updated, 'skipped': skipped};
  }
}

const refKinds = ['Счета', 'Типы ДДС', 'Группы', 'Статьи', 'Контрагенты', 'Теги'];
const refColumns = {
  'Счета': 'счет',
  'Типы ДДС': 'ТипДДС',
  'Группы': 'ГруппыДоходовРасходов',
  'Статьи': 'СтатьяДоходовРасходов',
  'Контрагенты': 'КонтрАгент',
  'Теги': 'Теги',
};

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final store = Store();
  final scroll = ScrollController();
  List<Map<String, Object?>> rows = [];
  bool busy = true;

  @override
  void initState() { super.initState(); reload(); }
  @override
  void dispose() { scroll.dispose(); super.dispose(); }

  Future<void> reload() async {
    final result = await store.entries();
    if (mounted) setState(() { rows = result; busy = false; });
  }

  String cash(int amount) => '${(amount / 100).toStringAsFixed(2)} ₽';
  int sum(String kind) => rows.where((r) => r['kind'] == kind).fold(0, (total, r) => total + (r['amount'] as int));

  String cell(List<Data?> row, Map<String, int> indexes, String key) {
    final index = indexes[key];
    if (index == null || index >= row.length) return '';
    return row[index]?.value?.toString().trim() ?? '';
  }

  double? number(String value) => double.tryParse(value.replaceAll(' ', '').replaceAll(',', '.'));
  int? integer(String value) => int.tryParse(value.trim());

  String date(String value) {
    final iso = RegExp(r'^(\d{4})[-/.](\d{1,2})[-/.](\d{1,2})').firstMatch(value);
    if (iso != null) return '${iso.group(1)}-${iso.group(2)!.padLeft(2, '0')}-${iso.group(3)!.padLeft(2, '0')}';
    final ru = RegExp(r'^(\d{1,2})[./](\d{1,2})[./](\d{4})').firstMatch(value);
    if (ru != null) return '${ru.group(3)}-${ru.group(2)!.padLeft(2, '0')}-${ru.group(1)!.padLeft(2, '0')}';
    final serial = number(value);
    if (serial != null && serial >= 1 && serial < 100000) {
      final d = DateTime(1899, 12, 30).add(Duration(days: serial.toInt()));
      return '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    }
    return '';
  }

  Map<String, int> findHeader(List<List<Data?>> rows, List<String> required) {
    for (var r = 0; r < rows.length; r++) {
      final indexes = <String, int>{};
      for (var i = 0; i < rows[r].length; i++) {
        final header = rows[r][i]?.value?.toString().trim() ?? '';
        if (header.isNotEmpty) indexes[header] = i;
      }
      if (required.every(indexes.containsKey)) return indexes;
    }
    return {};
  }

  Future<void> importBook() async {
    try {
      final picked = await FilePicker.pickFiles(type: FileType.custom, allowedExtensions: ['xlsx']);
      if (picked == null || picked.isEmpty) return;
      setState(() => busy = true);
      final Uint8List bytes = await picked.single.readAsBytes();
      final workbook = Excel.decodeBytes(bytes);
      final syncSheet = workbook.tables['Операции'];
      final exportedRefsSheet = workbook.tables['Справочники'];
      final legacyRefsSheet = workbook.tables['Справочник'];
      final legacySheet = workbook.tables['БД2013-23'];
      if (syncSheet == null && legacySheet == null) throw Exception('Нет листа «Операции» или «БД2013-23».');

      var referenceValues = 0;
      if (exportedRefsSheet != null) {
        final ix = findHeader(exportedRefsSheet.rows, ['Раздел', 'Значение']);
        if (ix.isNotEmpty) {
          final h = exportedRefsSheet.rows.indexWhere((r) => r.any((c) => c?.value?.toString().trim() == 'Раздел'));
          for (var r = h + 1; r < exportedRefsSheet.rows.length; r++) {
            final row = exportedRefsSheet.rows[r];
            final kind = cell(row, ix, 'Раздел');
            final name = cell(row, ix, 'Значение');
            final active = cell(row, ix, 'Активно').toLowerCase();
            if (!refKinds.contains(kind) || name.isEmpty) continue;
            await store.putRef(kind, name);
            referenceValues++;
            if (['нет', 'no', '0'].contains(active)) {
              for (final ref in await store.refs(kind)) {
                if (ref['name'] == name && (ref['active'] as int? ?? 1) == 1) {
                  await store.deactivate(ref['id'] as int);
                }
              }
            }
          }
        }
      }
      if (legacyRefsSheet != null) {
        final ix = findHeader(legacyRefsSheet.rows, ['счет']);
        if (ix.isNotEmpty) {
          final h = legacyRefsSheet.rows.indexWhere((r) => r.any((c) => c?.value?.toString().trim() == 'счет'));
          for (var r = h + 1; r < legacyRefsSheet.rows.length; r++) {
            for (final item in refColumns.entries) {
              final name = cell(legacyRefsSheet.rows[r], ix, item.value);
              if (name.isNotEmpty) {
                await store.putRef(item.key, name);
                referenceValues++;
              }
            }
          }
        }
      }

      var inserted = 0;
      var updated = 0;
      var skipped = 0;
      var badRows = 0;
      var usedSyncFormat = false;

      if (syncSheet != null) {
        final ix = findHeader(syncSheet.rows, ['Ключ синхронизации', 'Изменена UTC', 'Дата', 'Тип операции', 'Сумма, ₽']);
        if (ix.isNotEmpty) {
          usedSyncFormat = true;
          final h = syncSheet.rows.indexWhere((r) => r.any((c) => c?.value?.toString().trim() == 'Ключ синхронизации'));
          final input = <Map<String, Object?>>[];
          for (var r = h + 1; r < syncSheet.rows.length; r++) {
            final row = syncSheet.rows[r];
            final key = cell(row, ix, 'Ключ синхронизации');
            final opDate = date(cell(row, ix, 'Дата'));
            final kind = cell(row, ix, 'Тип операции');
            final amountValue = number(cell(row, ix, 'Сумма, ₽'));
            final stamp = cell(row, ix, 'Изменена UTC');
            if (key.isEmpty && opDate.isEmpty && (amountValue ?? 0) == 0) continue;
            if (key.isEmpty || opDate.isEmpty || amountValue == null ||
                (kind != 'Доход' && kind != 'Расход') || parseTimestamp(stamp) == null) {
              badRows++;
              continue;
            }
            input.add({
              'sync_key': key,
              'updated_at': stamp,
              'is_deleted': ['1', 'да', 'true', 'yes'].contains(cell(row, ix, 'Удалена').toLowerCase()) ? 1 : 0,
              'kind': kind,
              'date': opDate,
              'amount': (amountValue.abs() * 100).round(),
              'account': cell(row, ix, 'Счёт'),
              'cash_type': cell(row, ix, 'Тип ДДС'),
              'group_name': cell(row, ix, 'Группа'),
              'category': cell(row, ix, 'Статья').isEmpty ? 'Без категории' : cell(row, ix, 'Статья'),
              'counterparty': cell(row, ix, 'Контрагент'),
              'tags': cell(row, ix, 'Теги'),
              'note': cell(row, ix, 'Примечание'),
            });
          }
          final result = await store.syncEntries(input);
          inserted = result['inserted'] ?? 0;
          updated = result['updated'] ?? 0;
          skipped = result['skipped'] ?? 0;
        }
      }

      if (!usedSyncFormat && legacySheet != null) {
        final ix = findHeader(legacySheet.rows, ['ДатаЧисло', 'Сумма ДоходыФакт']);
        if (ix.isEmpty) throw Exception('Не найдены заголовки таблицы операций.');
        final h = legacySheet.rows.indexWhere((r) => r.any((c) => c?.value?.toString().trim() == 'ДатаЧисло'));
        final operations = <Map<String, Object?>>[];
        for (var r = h + 1; r < legacySheet.rows.length; r++) {
          final row = legacySheet.rows[r];
          final opDate = date(cell(row, ix, 'ДатаЧисло'));
          final income = number(cell(row, ix, 'Сумма ДоходыФакт'));
          final expense = number(cell(row, ix, 'Сумма РасходыФакт'));
          if (opDate.isEmpty) {
            if ((income ?? 0) != 0 || (expense ?? 0) != 0) badRows++;
            continue;
          }
          final account = cell(row, ix, 'счет');
          final cashType = cell(row, ix, 'ТипДДС');
          final group = cell(row, ix, 'ГруппыДоходовРасходов');
          final category = cell(row, ix, 'СтатьяДоходовРасходов');
          void add(String k, double a) => operations.add({
            'kind': k, 'date': opDate, 'account': account, 'cash_type': cashType,
            'group_name': group, 'category': category.isEmpty ? (group.isEmpty ? 'Без категории' : group) : category,
            'counterparty': cell(row, ix, 'КонтрАгент'), 'tags': cell(row, ix, 'Теги'),
            'note': cell(row, ix, 'примечание'), 'amount': (a.abs() * 100).round(),
          });
          if (income != null && income != 0) add('Доход', income);
          if (expense != null && expense != 0) add('Расход', expense);
        }
        inserted = await store.importLegacyEntries(operations);
        skipped = operations.length - inserted;
      }

      if (!mounted) return;
      final summary = usedSyncFormat
          ? 'Новых: $inserted\nОбновлено: $updated\nПропущено: $skipped\nОшибочных строк: $badRows\nСправочников: $referenceValues'
          : 'Добавлено: $inserted\nСовпадающих пропущено: $skipped\nОшибочных строк: $badRows\nСправочников: $referenceValues';
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Импорт завершён'),
          content: Text(summary),
          actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('Понятно'))],
        ),
      );
      await reload();
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Ошибка импорта: $error')));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
  Future<void> exportExcel() async {
    try {
      final allRows = await store.entries(includeDeleted: true);
      final workbook = Excel.createExcel();
      final operationsSheet = workbook['Операции'];
      operationsSheet.appendRow([
        TextCellValue('ID'),
        TextCellValue('Ключ синхронизации'),
        TextCellValue('Изменена UTC'),
        TextCellValue('Удалена'),
        TextCellValue('Дата'),
        TextCellValue('Тип операции'),
        TextCellValue('Сумма, ₽'),
        TextCellValue('Счёт'),
        TextCellValue('Тип ДДС'),
        TextCellValue('Группа'),
        TextCellValue('Статья'),
        TextCellValue('Контрагент'),
        TextCellValue('Теги'),
        TextCellValue('Примечание'),
      ]);
      for (final row in allRows) {
        operationsSheet.appendRow([
          TextCellValue('${row['id']}'),
          TextCellValue('${row['sync_key'] ?? ''}'),
          TextCellValue('${row['updated_at'] ?? ''}'),
          TextCellValue((row['is_deleted'] as int? ?? 0) == 1 ? 'Да' : 'Нет'),
          TextCellValue('${row['date'] ?? ''}'),
          TextCellValue('${row['kind'] ?? ''}'),
          DoubleCellValue((row['amount'] as int) / 100),
          TextCellValue('${row['account'] ?? ''}'),
          TextCellValue('${row['cash_type'] ?? ''}'),
          TextCellValue('${row['group_name'] ?? ''}'),
          TextCellValue('${row['category'] ?? ''}'),
          TextCellValue('${row['counterparty'] ?? ''}'),
          TextCellValue('${row['tags'] ?? ''}'),
          TextCellValue('${row['note'] ?? ''}'),
        ]);
      }

      final refsSheet = workbook['Справочники'];
      refsSheet.appendRow([TextCellValue('Раздел'), TextCellValue('Значение'), TextCellValue('Активно')]);
      for (final kind in refKinds) {
        final refs = await store.refs(kind);
        for (final ref in refs) {
          refsSheet.appendRow([
            TextCellValue(kind),
            TextCellValue('${ref['name'] ?? ''}'),
            TextCellValue((ref['active'] as int? ?? 1) == 1 ? 'Да' : 'Нет'),
          ]);
        }
      }

      final bytes = workbook.encode();
      if (bytes == null) throw Exception('Не удалось сформировать Excel-файл.');
      final savedPath = await FilePicker.saveFile(
        fileName: 'Мои_финансы.xlsx',
        bytes: Uint8List.fromList(bytes),
        type: FileType.custom,
        allowedExtensions: ['xlsx'],
      );
      if (savedPath != null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Excel-файл сохранён.')));
      }
    } catch (error) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Ошибка экспорта: $error')));
    }
  }

  Future<void> manageRefs() async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => RefsPage(store: store)));
  }

  Future<void> editOperation([Map<String, Object?>? existing]) async {
    final types = await store.values('Типы ДДС');
    final accounts = await store.values('Счета');
    final groups = await store.values('Группы');
    final categories = await store.values('Статьи');
    final partners = await store.values('Контрагенты');
    final tags = await store.values('Теги');
    if (!mounted) return;

    List<String> choices(List<String> values, String key) {
      final current = existing?[key] as String? ?? '';
      if (current.isNotEmpty && !values.contains(current)) return [current, ...values];
      return values;
    }

    final accountChoices = choices(accounts, 'account');
    final typeChoices = choices(types, 'cash_type');
    final groupChoices = choices(groups, 'group_name');
    final categoryChoices = choices(categories, 'category');
    final partnerChoices = choices(partners, 'counterparty');
    final tagChoices = choices(tags, 'tags');
    String kind = existing?['kind'] as String? ?? 'Расход';
    String? account = (existing?['account'] as String?) ?? accountChoices.firstOrNull;
    String? type = (existing?['cash_type'] as String?) ?? typeChoices.firstOrNull;
    String? group = (existing?['group_name'] as String?) ?? groupChoices.firstOrNull;
    String? category = (existing?['category'] as String?) ?? categoryChoices.firstOrNull;
    String? partner = (existing?['counterparty'] as String?) ?? partnerChoices.firstOrNull;
    String? tag = (existing?['tags'] as String?) ?? tagChoices.firstOrNull;
    final amount = TextEditingController(text: existing == null ? '' : ((existing['amount'] as int) / 100).toStringAsFixed(2));
    final note = TextEditingController(text: existing?['note'] as String? ?? '');
    final dateController = TextEditingController(text: existing?['date'] as String? ?? DateTime.now().toIso8601String().substring(0, 10));
    final form = GlobalKey<FormState>();

    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, update) => AlertDialog(
          title: Text(existing == null ? 'Новая операция' : 'Изменить операцию'),
          content: SingleChildScrollView(
            child: Form(
              key: form,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                DropdownButtonFormField<String>(value: kind, items: ['Расход', 'Доход'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => update(() => kind = v!), decoration: const InputDecoration(labelText: 'Операция')),
                TextFormField(controller: dateController, decoration: const InputDecoration(labelText: 'Дата (ГГГГ-ММ-ДД)'), validator: (v) => date(v ?? '').isEmpty ? 'Введите дату' : null),
                TextFormField(controller: amount, keyboardType: const TextInputType.numberWithOptions(decimal: true), decoration: const InputDecoration(labelText: 'Сумма, ₽'), validator: (v) => number(v ?? '') == null ? 'Введите сумму' : null),
                _drop('Счёт', accountChoices, account, (v) => update(() => account = v)),
                _drop('Тип ДДС', typeChoices, type, (v) => update(() => type = v)),
                _drop('Группа', groupChoices, group, (v) => update(() => group = v)),
                _drop('Статья', categoryChoices, category, (v) => update(() => category = v)),
                _drop('Контрагент', partnerChoices, partner, (v) => update(() => partner = v)),
                _drop('Тег', tagChoices, tag, (v) => update(() => tag = v)),
                TextField(controller: note, decoration: const InputDecoration(labelText: 'Примечание')),
              ]),
            ),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Отмена')),
            FilledButton(onPressed: () { if (form.currentState!.validate()) Navigator.pop(dialogContext, true); }, child: const Text('Сохранить')),
          ],
        ),
      ),
    );

    if (saved == true) {
      final data = <String, Object?>{
        'kind': kind,
        'date': date(dateController.text),
        'account': account ?? '',
        'cash_type': type ?? '',
        'group_name': group ?? '',
        'category': category ?? '',
        'counterparty': partner ?? '',
        'tags': tag ?? '',
        'note': note.text.trim(),
        'amount': (number(amount.text)! * 100).round(),
      };
      if (existing == null) {
        await store.addEntry(data);
      } else {
        await store.updateEntry(existing['id'] as int, data);
      }
      await reload();
    }
    amount.dispose();
    note.dispose();
    dateController.dispose();
  }

  Widget _drop(String label, List<String> items, String? selected, ValueChanged<String?> changed) => DropdownButtonFormField<String>(
        value: items.contains(selected) ? selected : null,
        decoration: InputDecoration(labelText: label),
        items: items.map((v) => DropdownMenuItem(value: v, child: Text(v, overflow: TextOverflow.ellipsis))).toList(),
        onChanged: items.isEmpty ? null : changed,
      );

  void toStart() {
    if (scroll.hasClients) scroll.animateTo(0, duration: const Duration(milliseconds: 350), curve: Curves.easeOut);
  }

  void toEnd() {
    if (scroll.hasClients) scroll.animateTo(scroll.position.maxScrollExtent, duration: const Duration(milliseconds: 350), curve: Curves.easeOut);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: const Text('Мои финансы'),
          actions: [
            PopupMenuButton<String>(
              onSelected: (value) {
                if (value == 'refs') manageRefs();
                if (value == 'import') importBook();
                if (value == 'export') exportExcel();
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'refs', child: Text('Справочники')),
                PopupMenuItem(value: 'import', child: Text('Импорт Excel')),
                PopupMenuItem(value: 'export', child: Text('Выгрузить Excel')),
              ],
            ),
          ],
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: busy ? null : () => editOperation(),
          icon: const Icon(Icons.add),
          label: const Text('Операция'),
        ),
        body: busy
            ? const Center(child: CircularProgressIndicator())
            : Column(
                children: [
                  Card(
                    margin: const EdgeInsets.all(12),
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: [
                          Text('Доходы\n${cash(sum('Доход'))}', textAlign: TextAlign.center),
                          Text('Расходы\n${cash(sum('Расход'))}', textAlign: TextAlign.center),
                          Text('Баланс\n${cash(sum('Доход') - sum('Расход'))}', textAlign: TextAlign.center),
                        ],
                      ),
                    ),
                  ),
                  Expanded(
                    child: rows.isEmpty
                        ? const Center(child: Text('Импортируйте Excel через меню ⋮'))
                        : ListView.builder(
                            controller: scroll,
                            itemCount: rows.length,
                            itemBuilder: (context, index) {
                              final row = rows[index];
                              return ListTile(
                                onTap: () => editOperation(row),
                                title: Text('${row['category']}'),
                                subtitle: Text('${row['date']} · ${row['account']} · ${row['group_name']}'),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text('${row['kind'] == 'Доход' ? '+' : '−'}${cash(row['amount'] as int)}'),
                                    IconButton(
                                      tooltip: 'Удалить операцию',
                                      icon: const Icon(Icons.delete_outline),
                                      onPressed: () async {
                                        final confirmed = await showDialog<bool>(
                                          context: context,
                                          builder: (dialogContext) => AlertDialog(
                                            title: const Text('Удалить операцию?'),
                                            content: Text('${row['category']} · ${cash(row['amount'] as int)}'),
                                            actions: [
                                              TextButton(
                                                onPressed: () => Navigator.pop(dialogContext, false),
                                                child: const Text('Отмена'),
                                              ),
                                              FilledButton(
                                                onPressed: () => Navigator.pop(dialogContext, true),
                                                child: const Text('Удалить'),
                                              ),
                                            ],
                                          ),
                                        );
                                        if (confirmed == true) {
                                          await store.deleteEntry(row['id'] as int);
                                          await reload();
                                        }
                                      },
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                  ),
                  SafeArea(
                    top: false,
                    child: Padding(
                      padding: const EdgeInsets.only(left: 12, right: 96, top: 4, bottom: 4),
                      child: Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: toStart,
                              icon: const Icon(Icons.vertical_align_top),
                              label: const Text('В начало'),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: toEnd,
                              icon: const Icon(Icons.vertical_align_bottom),
                              label: const Text('В конец'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
      );
}

class RefsPage extends StatefulWidget {
  final Store store;
  const RefsPage({super.key, required this.store});
  @override
  State<RefsPage> createState() => _RefsPageState();
}

class _RefsPageState extends State<RefsPage> {
  String kind = refKinds.first;
  List<Map<String, Object?>> data = [];

  @override
  void initState() { super.initState(); load(); }
  Future<void> load() async {
    final result = await widget.store.refs(kind);
    if (mounted) setState(() => data = result);
  }

  Future<void> edit([Map<String, Object?>? row]) async {
    final controller = TextEditingController(text: row == null ? '' : row['name'] as String);
    final saved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(row == null ? 'Добавить значение' : 'Изменить значение'),
        content: TextField(controller: controller, autofocus: true, decoration: const InputDecoration(labelText: 'Название')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Отмена')),
          FilledButton(onPressed: () { if (controller.text.trim().isNotEmpty) Navigator.pop(dialogContext, true); }, child: const Text('Сохранить')),
        ],
      ),
    );
    if (saved == true) {
      await widget.store.putRef(kind, controller.text.trim(), id: row == null ? null : row['id'] as int);
      await load();
    }
    controller.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Справочники')),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: DropdownButtonFormField<String>(
                value: kind,
                decoration: const InputDecoration(labelText: 'Раздел справочника'),
                items: refKinds.map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(),
                onChanged: (value) async {
                  if (value == null) return;
                  setState(() { kind = value; data = []; });
                  await load();
                },
              ),
            ),
            Expanded(
              child: data.isEmpty
                  ? const Center(child: Text('Пока нет значений. Нажмите «Добавить».'))
                  : ListView(
                      children: data.map((row) {
                        final active = row['active'] as int? ?? 1;
                        return ListTile(
                          title: Text(row['name'] as String),
                          subtitle: active == 1 ? null : const Text('Неактивно'),
                          onTap: () => edit(row),
                          trailing: IconButton(
                            icon: const Icon(Icons.delete_outline),
                            onPressed: active == 0 ? null : () async {
                              await widget.store.deactivate(row['id'] as int);
                              await load();
                            },
                          ),
                        );
                      }).toList(),
                    ),
            ),
          ],
        ),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: () => edit(),
          icon: const Icon(Icons.add),
          label: const Text('Добавить'),
        ),
      );
}
