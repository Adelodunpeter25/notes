import 'dart:async';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../widgets/service_provider.dart';
import '../widgets/note_list.dart';
import '../widgets/editor_view.dart';
import '../widgets/folders_view.dart';
import '../utils/dialogs.dart';
import '../pages/auth_page.dart';
import '../services/sync_service.dart';

import '../models/user.dart';
import '../database/daos.dart';
import '../database/database.dart' hide User;

enum ScreenType { folders, notes, editor }

class AppLayout extends StatefulWidget {
  const AppLayout({super.key});

  @override
  State<AppLayout> createState() => _AppLayoutState();
}

class _AppLayoutState extends State<AppLayout> {
  ScreenType _currentScreen = ScreenType.folders;
  int _selectedFolderIndex = 0; // 0 = All Notes
  Note? _selectedNote;
  
  User? _currentUser;
  Stream<List<FolderWithCount>>? _foldersStream;
  StreamSubscription? _quickActionSub;
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _loadData();
  }

  @override
  void dispose() {
    _quickActionSub?.cancel();
    super.dispose();
  }

  Future<void> _loadData() async {
    if (_currentUser != null) return;
    final services = ServiceProvider.of(context);
    final user = await services.authService.getCurrentUser();
    if (mounted) {
      setState(() {
        _currentUser = user;
        _isLoading = false;
        if (user != null) {
          _foldersStream = services.folderService.watchFolders(user.id);
          _setupQuickActions(services, user.id);
        }
      });
      _performSync();
    }
  }

  Future<void> _handleNewFolder() async {
    if (_currentUser == null) return;
    final services = ServiceProvider.of(context);
    final folderName = await DialogUtils.showTextInputDialog(
      context: context,
      title: 'New Folder',
      placeholder: 'Enter folder name',
      primaryButtonText: 'Create',
    );
    if (folderName != null && folderName.trim().isNotEmpty) {
      await services.folderService.createFolder(
        folderName.trim(),
        _currentUser!.id,
      );
    }
  }

  void _setupQuickActions(ServiceProvider services, String userId) {
    _quickActionSub?.cancel();
    _quickActionSub = services.quickActionService.onActionTriggered.listen((type) async {
      if (type == 'new_note') {
        final newNote = await services.noteService.createNote(
          title: '',
          content: '',
          userId: userId,
          folderId: null,
        );
        _onNoteSelected(newNote);
      } else if (type == 'new_folder') {
        setState(() {
          _currentScreen = ScreenType.folders;
        });
        // Delay slightly to ensure FoldersView is rendered if we were on Notes
        Future.delayed(const Duration(milliseconds: 300), () {
          if (mounted) _handleNewFolder();
        });
      }
    });

    services.quickActionService.updateShortcuts();
  }

  Future<void> _performSync() async {
    if (!mounted || _currentUser == null) return;
    final services = ServiceProvider.of(context);
    try {
      await services.syncService.syncData(_currentUser!.id);
      // Reminders are device-local — the server never sees them — so after
      // each sync we reconcile against the synced note state: reminders whose
      // notes were deleted (here or on another device) are dropped and their
      // pending notifications cancelled.
      await services.reminderService.rescheduleAll(userId: _currentUser!.id);
    } on SessionExpiredException {
      // Token is no longer valid: sign out and return to the login screen.
      // Local notes and queued changes are kept and sync after the next login.
      await services.authService.logout();
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(
          builder: (_) => AuthPage(authService: services.authService),
        ),
        (_) => false,
      );
      messenger.showSnackBar(
        const SnackBar(content: Text('Your session expired. Please sign in again.')),
      );
    }
  }

  void _onNoteSelected(Note note) {
    setState(() {
      _selectedNote = note;
      _currentScreen = ScreenType.editor;
    });
  }

  void _onBackFromEditor() {
    FocusScope.of(context).unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _currentScreen = ScreenType.notes;
    });
    if (_currentUser != null) {
      final services = ServiceProvider.of(context);
      services.noteService.autoDeleteEmptyNotes(_currentUser!.id);
    }
  }

  void _onFolderSelected(int index) {
    setState(() {
      _selectedFolderIndex = index;
      _currentScreen = ScreenType.notes;
    });
  }

  void _onBackFromNotes() {
    FocusScope.of(context).unfocus();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _currentScreen = ScreenType.folders;
      _selectedNote = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Scaffold(
        body: Center(child: CupertinoActivityIndicator()),
      );
    }

    if (_currentUser == null) {
      return const Scaffold(
        body: Center(child: Text('Not logged in')),
      );
    }

    final services = ServiceProvider.of(context);

    return StreamBuilder<List<FolderWithCount>>(
      stream: _foldersStream,
      builder: (context, folderSnapshot) {
        final folders = folderSnapshot.data ?? [];

        // Determine filter
        final NoteFilter filter;
        if (_selectedFolderIndex == 0) {
          filter = const NoteFilter.all();
        } else if (_selectedFolderIndex == folders.length + 1) {
          filter = const NoteFilter.trash();
        } else if (_selectedFolderIndex - 1 < folders.length) {
          filter = NoteFilter.folder(folders[_selectedFolderIndex - 1].folder.id);
        } else {
          filter = const NoteFilter.all();
        }

        // Get current folder name for app bar
        String currentFolderName;
        if (_selectedFolderIndex == 0) {
          currentFolderName = 'All Notes';
        } else if (_selectedFolderIndex == folders.length + 1) {
          currentFolderName = 'Trash';
        } else if (_selectedFolderIndex - 1 < folders.length) {
          currentFolderName = folders[_selectedFolderIndex - 1].folder.name;
        } else {
          currentFolderName = 'All Notes';
        }

        Widget screen;
        switch (_currentScreen) {
          case ScreenType.folders:
            screen = FoldersView(
              key: const ValueKey('folders_screen'),
              folders: folders,
              onFolderSelected: _onFolderSelected,
              userId: _currentUser!.id,
              onNewNote: () async {
                final newNote = await services.noteService.createNote(
                  title: '',
                  content: '',
                  userId: _currentUser!.id,
                  folderId: null,
                );
                _onNoteSelected(newNote);
              },
              onNewFolder: _handleNewFolder,
              onSync: _performSync,
            );
            break;
          case ScreenType.notes:
            screen = NoteList(
              key: ValueKey('list_${filter.type}_${filter.folderId}'),
              filter: filter,
              folderName: currentFolderName,
              onNoteSelected: _onNoteSelected,
              onMenuPressed: _onBackFromNotes,
              onNewNote: () async {
                String? folderId;
                if (_selectedFolderIndex > 0 && _selectedFolderIndex <= folders.length) {
                  folderId = folders[_selectedFolderIndex - 1].folder.id;
                }
                final newNote = await services.noteService.createNote(
                  title: '',
                  content: '',
                  userId: _currentUser!.id,
                  folderId: folderId,
                );
                _onNoteSelected(newNote);
              },
              onSync: _performSync,
            );
            break;
          case ScreenType.editor:
            screen = EditorView(
              key: ValueKey('editor_${_selectedNote!.id}'),
              note: _selectedNote!,
              onBack: _onBackFromEditor,
              onNoteUpdated: (updatedNote) {
                setState(() {
                  _selectedNote = updatedNote;
                });
              },
            );
            break;
        }

        return PopScope(
          canPop: false,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            if (_currentScreen == ScreenType.editor) {
              _onBackFromEditor();
            } else if (_currentScreen == ScreenType.notes) {
              _onBackFromNotes();
            } else {
              SystemNavigator.pop();
            }
          },
          child: Scaffold(
            body: AnimatedSwitcher(
              duration: const Duration(milliseconds: 250),
              transitionBuilder: (child, animation) {
                if (child.key == const ValueKey('folders_screen')) {
                  return FadeTransition(opacity: animation, child: child);
                }
                return SlideTransition(
                  position: Tween<Offset>(
                    begin: const Offset(1.0, 0.0),
                    end: Offset.zero,
                  ).animate(CurvedAnimation(
                    parent: animation,
                    curve: Curves.easeOutCubic,
                  )),
                  child: child,
                );
              },
              child: screen,
            ),
          ),
        );
      },
    );
  }
}
