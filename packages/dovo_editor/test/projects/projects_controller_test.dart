// OWNER: UX-05
//
// ProjectsController (ux.md §5.4) over the fake repository: listing, sort (persisted), search,
// rename/duplicate with typed failures, the delete undo window (commit on expiry, on demand and on
// dispose; failures reported), recovery restore/discard, and the failure → copy mapping.

import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_editor/src/projects/projects_controller.dart';
import 'package:dovo_editor/dovo_editor.dart';
import 'package:dovo_editor_core/store.dart';

import '../support/support.dart';
import 'projects_test_support.dart';

({ProviderContainer container, ProjectsController controller}) _mountController(
  ProjectsRepository repo, {
  EditorPrefs? prefs,
  bool autoDisposeTearDown = true,
}) {
  final container = ProviderContainer(
    overrides: [
      projectsControllerProvider.overrideWith(() => ProjectsController(repo, prefs ?? EditorPrefs.memory())),
    ],
  );
  final sub = container.listen(projectsControllerProvider, (_, __) {});
  if (autoDisposeTearDown) {
    addTearDown(() {
      sub.close();
      container.dispose();
    });
  }
  return (container: container, controller: container.read(projectsControllerProvider.notifier));
}

List<String> _names(ProjectsState s) => [for (final p in s.visible) p.name];

void main() {
  group('listing, sort and search', () {
    test('starts loading, then lists the repository summaries newest first', () async {
      final repo = ProjectsRepository()
        ..add(projectNamed('Old', updatedAt: DateTime.utc(2026, 10, 1)))
        ..add(projectNamed('New', updatedAt: DateTime.utc(2026, 10, 8)));
      final m = _mountController(repo);
      expect(m.container.read(projectsControllerProvider).projects.isLoading, isTrue);
      await pumpEventQueue();
      expect(_names(m.container.read(projectsControllerProvider)), ['New', 'Old']);
      expect(m.container.read(projectsControllerProvider).count, 2);
      expect(repo.calls, contains('recoverable'));
    });

    test('follows repository changes', () async {
      final repo = ProjectsRepository()..add(projectNamed('A'));
      final m = _mountController(repo);
      await pumpEventQueue();
      repo.add(projectNamed('B', updatedAt: DateTime.utc(2026, 10, 9)));
      await pumpEventQueue();
      expect(_names(m.container.read(projectsControllerProvider)), ['B', 'A']);
    });

    test('sort by name is case-insensitive, remembered, and restored on the next start', () async {
      final prefs = EditorPrefs.memory();
      final repo = ProjectsRepository()
        ..add(projectNamed('beach', updatedAt: DateTime.utc(2026, 10, 1)))
        ..add(projectNamed('Alps', updatedAt: DateTime.utc(2026, 10, 2)))
        ..add(projectNamed('City', updatedAt: DateTime.utc(2026, 10, 3)));
      final m = _mountController(repo, prefs: prefs);
      await pumpEventQueue();
      expect(_names(m.container.read(projectsControllerProvider)), ['City', 'Alps', 'beach']);
      m.controller.setSort(ProjectSort.name);
      expect(_names(m.container.read(projectsControllerProvider)), ['Alps', 'beach', 'City']);
      await pumpEventQueue();
      expect(prefs.projectsSort, ProjectSortPreference.name);

      final again = _mountController(repo, prefs: prefs);
      await pumpEventQueue();
      expect(again.container.read(projectsControllerProvider).sort, ProjectSort.name);
    });

    test('search matches names case-insensitively and is offered above 8 projects', () async {
      final repo = ProjectsRepository();
      for (var i = 1; i <= 8; i++) {
        repo.add(projectNamed('Clip $i', updatedAt: DateTime.utc(2026, 10, i)));
      }
      final m = _mountController(repo);
      await pumpEventQueue();
      expect(m.container.read(projectsControllerProvider).searchable, isFalse);
      repo.add(projectNamed('Goa Trip', updatedAt: DateTime.utc(2026, 10, 9)));
      await pumpEventQueue();
      expect(m.container.read(projectsControllerProvider).searchable, isTrue);
      m.controller.setQuery('  goa ');
      expect(_names(m.container.read(projectsControllerProvider)), ['Goa Trip']);
      m.controller.setQuery('nothing');
      expect(m.container.read(projectsControllerProvider).visible, isEmpty);
      expect(m.container.read(projectsControllerProvider).count, 9);
    });

    test('a listing failure is an error state that refresh recovers from', () async {
      final repo = ProjectsRepository()
        ..failListing = const StoreFailure(StoreFailureKind.io)
        ..add(projectNamed('A'));
      final m = _mountController(repo);
      await pumpEventQueue();
      expect(m.container.read(projectsControllerProvider).projects.hasError, isTrue);
      await m.controller.refresh();
      await pumpEventQueue();
      expect(_names(m.container.read(projectsControllerProvider)), ['A']);
    });

    test('totalBytes adds what each project owns, leaving out pending deletions', () async {
      final repo = ProjectsRepository();
      final a = repo.add(projectNamed('A'), const SummaryExtras(bytes: 1000));
      repo.add(projectNamed('B'), const SummaryExtras(bytes: 500));
      final m = _mountController(repo);
      await pumpEventQueue();
      expect(m.container.read(projectsControllerProvider).totalBytes, 1500);
      m.controller.requestDelete(a);
      expect(m.container.read(projectsControllerProvider).totalBytes, 500);
    });
  });

  group('actions', () {
    test('rename trims and validates 1–80 characters before calling the repository', () async {
      final repo = ProjectsRepository();
      final id = repo.add(projectNamed('Trip'));
      final m = _mountController(repo);
      await pumpEventQueue();
      await m.controller.rename(id, '  Goa  ');
      await pumpEventQueue();
      expect(m.container.read(projectsControllerProvider).summaryOf(id)!.name, 'Goa');
      await expectLater(m.controller.rename(id, '   '), throwsA(isA<ProjectInvalidNameFailure>()));
      await expectLater(m.controller.rename(id, 'x' * 81), throwsA(isA<ProjectInvalidNameFailure>()));
      expect(repo.calls.where((call) => call.startsWith('rename')), hasLength(1));
    });

    test('repository errors become typed failures', () async {
      final repo = ProjectsRepository();
      final id = repo.add(projectNamed('Open one'));
      final m = _mountController(repo);
      repo.failNext['rename'] = const StoreFailure(StoreFailureKind.busy);
      await expectLater(m.controller.rename(id, 'New'), throwsA(isA<ProjectBusyFailure>()));
      repo.failNext['duplicate'] = const StoreFailure(StoreFailureKind.diskFull);
      await expectLater(m.controller.duplicate(id), throwsA(isA<ProjectDiskFullFailure>()));
      await expectLater(m.controller.duplicate(ProjectId('pr_missing')), throwsA(isA<ProjectNotFoundFailure>()));
      repo.failNext['create'] = ArgumentError('name');
      await expectLater(m.controller.create(const EmptyProjectSpec(name: '')), throwsA(isA<ProjectInvalidNameFailure>()));
    });

    test('duplicate names copies "<name> copy", then "<name> copy 2"', () async {
      final repo = ProjectsRepository();
      final id = repo.add(projectNamed('Reel'));
      final m = _mountController(repo);
      final first = await m.controller.duplicate(id);
      final second = await m.controller.duplicate(id);
      await pumpEventQueue();
      expect(m.container.read(projectsControllerProvider).summaryOf(first)!.name, 'Reel copy');
      expect(m.container.read(projectsControllerProvider).summaryOf(second)!.name, 'Reel copy 2');
    });

    test('create returns the new project', () async {
      final repo = ProjectsRepository();
      final m = _mountController(repo);
      final id = await m.controller.create(const EmptyProjectSpec(name: 'Fresh'));
      expect(repo.projects[id]!.name, 'Fresh');
    });
  });

  group('delete with an undo window', () {
    test('hides at once and deletes when the window ends', () {
      fakeAsync((async) {
        final repo = ProjectsRepository();
        final id = repo.add(projectNamed('Gone'));
        repo.add(projectNamed('Kept'));
        final m = _mountController(repo, autoDisposeTearDown: false);
        async.flushMicrotasks();
        m.controller.requestDelete(id);
        expect(_names(m.container.read(projectsControllerProvider)), ['Kept']);
        expect(m.container.read(projectsControllerProvider).pendingDelete, {id});
        async.elapse(projectUndoWindow - const Duration(milliseconds: 1));
        expect(repo.calls, isNot(contains('delete:$id')));
        async.elapse(const Duration(milliseconds: 2));
        expect(repo.calls, contains('delete:$id'));
        expect(repo.projects.containsKey(id), isFalse);
        expect(m.container.read(projectsControllerProvider).pendingDelete, isEmpty);
        m.container.dispose();
      });
    });

    test('undo brings the project back and nothing is deleted', () {
      fakeAsync((async) {
        final repo = ProjectsRepository();
        final id = repo.add(projectNamed('Back'));
        final m = _mountController(repo, autoDisposeTearDown: false);
        async.flushMicrotasks();
        m.controller.requestDelete(id);
        async.elapse(const Duration(seconds: 2));
        m.controller.undoLatestDelete();
        expect(_names(m.container.read(projectsControllerProvider)), ['Back']);
        async.elapse(const Duration(seconds: 10));
        expect(repo.calls, isNot(contains('delete:$id')));
        m.container.dispose();
      });
    });

    test('several pending deletions: undo restores the latest', () {
      fakeAsync((async) {
        final repo = ProjectsRepository();
        final a = repo.add(projectNamed('A'));
        final b = repo.add(projectNamed('B'));
        final m = _mountController(repo, autoDisposeTearDown: false);
        async.flushMicrotasks();
        m.controller
          ..requestDelete(a)
          ..requestDelete(b)
          ..undoLatestDelete();
        expect(m.container.read(projectsControllerProvider).pendingDelete, {a});
        async.elapse(projectUndoWindow);
        expect(repo.calls, contains('delete:$a'));
        expect(repo.calls, isNot(contains('delete:$b')));
        m.container.dispose();
      });
    });

    test('commitPendingDeletes deletes now (app hidden)', () async {
      final repo = ProjectsRepository();
      final id = repo.add(projectNamed('Now'));
      final m = _mountController(repo);
      await pumpEventQueue();
      m.controller.requestDelete(id);
      await m.controller.commitPendingDeletes();
      expect(repo.projects.containsKey(id), isFalse);
      expect(m.container.read(projectsControllerProvider).pendingDelete, isEmpty);
    });

    test('disposing the controller still deletes what was not undone', () async {
      final repo = ProjectsRepository();
      final id = repo.add(projectNamed('Leaving'));
      final m = _mountController(repo, autoDisposeTearDown: false);
      await pumpEventQueue();
      m.controller.requestDelete(id);
      m.container.dispose();
      await pumpEventQueue();
      expect(repo.projects.containsKey(id), isFalse);
    });

    test('a failed deletion brings the card back and reports why', () async {
      final repo = ProjectsRepository();
      final id = repo.add(projectNamed('Open'));
      final m = _mountController(repo);
      await pumpEventQueue();
      final notices = <ProjectsNotice>[];
      final sub = m.controller.notices.listen(notices.add);
      repo.failNext['delete'] = const StoreFailure(StoreFailureKind.busy);
      m.controller.requestDelete(id);
      await m.controller.commitPendingDeletes();
      await pumpEventQueue();
      expect(_names(m.container.read(projectsControllerProvider)), ['Open']);
      expect(notices.single.failure, isA<ProjectBusyFailure>());
      expect(notices.single.text, 'Couldn\'t delete "Open". Close it in the editor, then try again.');
      await sub.cancel();
    });

    test('the provider commits pending deletions when the screen goes away', () async {
      final h = EditorTestHarness(repository: ProjectsRepository());
      final id = (h.repository as ProjectsRepository).add(projectNamed('X'));
      final container = h.container();
      final sub = container.listen(projectsControllerProvider, (_, __) {});
      await pumpEventQueue();
      container.read(projectsControllerProvider.notifier).requestDelete(id);
      sub.close();
      await pumpEventQueue();
      expect(h.repository.projects.containsKey(id), isFalse);
    });
  });

  group('recovery', () {
    RecoverableSession sessionOf(ProjectId id, String name) => RecoverableSession(
          projectId: id,
          projectName: name,
          journalRevision: 4,
          mainRevision: 3,
          journalSavedAt: DateTime.utc(2026, 10, 8),
        );

    test('lists recoverable sessions; restore promotes the journal and closes the project for the editor', () async {
      final repo = ProjectsRepository();
      final id = repo.add(projectNamed('Crashed'));
      repo.recoverableSessions.add(sessionOf(id, 'Crashed'));
      final m = _mountController(repo);
      await pumpEventQueue();
      expect(m.container.read(projectsControllerProvider).recoverable, hasLength(1));
      expect(m.container.read(projectsControllerProvider).summaryOf(id)!.hasRecovery, isTrue);
      final restored = await m.controller.restore(m.container.read(projectsControllerProvider).recoverable.single);
      expect(restored, id);
      expect(repo.calls, containsAllInOrder(['restore:$id', 'close:$id']));
      expect(repo.openProjects, isEmpty);
      expect(m.container.read(projectsControllerProvider).recoverable, isEmpty);
    });

    test('discard deletes the journal and refreshes the list', () async {
      final repo = ProjectsRepository();
      final id = repo.add(projectNamed('Crashed'));
      repo.recoverableSessions.add(sessionOf(id, 'Crashed'));
      final m = _mountController(repo);
      await pumpEventQueue();
      await m.controller.discard(m.container.read(projectsControllerProvider).recoverable.single);
      expect(repo.calls, contains('discard:$id'));
      expect(m.container.read(projectsControllerProvider).recoverable, isEmpty);
    });
  });

  test('every failure has a title and a next step', () {
    const kinds = {
      StoreFailureKind.busy: ProjectBusyFailure,
      StoreFailureKind.notFound: ProjectNotFoundFailure,
      StoreFailureKind.diskFull: ProjectDiskFullFailure,
      StoreFailureKind.newerSchema: ProjectNeedsNewerAppFailure,
      StoreFailureKind.corrupt: ProjectCorruptFailure,
      StoreFailureKind.io: ProjectIoFailure,
    };
    kinds.forEach((kind, type) {
      final failure = ProjectsFailure.from(StoreFailure(kind));
      expect(failure.runtimeType, type);
      expect(failure.message.title, isNotEmpty);
      expect(failure.message.detail, isNotEmpty);
    });
    expect(ProjectsFailure.from(ArgumentError('x')), isA<ProjectInvalidNameFailure>());
    expect(ProjectsFailure.from(const ProjectBusyFailure()), isA<ProjectBusyFailure>());
    expect(ProjectsFailure.from(Exception('x')), isA<ProjectIoFailure>());
  });

  test('the provider reads the repository and preferences of the harness', () async {
    final h = EditorTestHarness(prefs: EditorPrefs.memory({EditorPrefKeys.projectsSort: 'name'}));
    final c = h.container();
    final sub = c.listen(projectsControllerProvider, (_, __) {});
    addTearDown(sub.close);
    expect(c.read(projectsControllerProvider).sort, ProjectSort.name);
    expect(c.read(projectsClockProvider)(), isA<DateTime>());
  });
}
