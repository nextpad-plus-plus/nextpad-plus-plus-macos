#import "TabManager.h"
#import "EditorView.h"
#import "PreferencesWindowController.h"

// ── NppDropView ──────────────────────────────────────────────────────────────
@implementation NppDropView

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        // Register both modern (file URL) and legacy (filenames) pasteboard types
        // so drops from Finder work on all macOS 11+ versions.
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL, NSFilenamesPboardType]];
    }
    return self;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    NSDictionary *opts = @{NSPasteboardURLReadingFileURLsOnlyKey: @YES};
    if ([sender.draggingPasteboard canReadObjectForClasses:@[[NSURL class]] options:opts])
        return NSDragOperationCopy;
    return NSDragOperationNone;
}

- (NSDragOperation)draggingUpdated:(id<NSDraggingInfo>)sender {
    return [self draggingEntered:sender];
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];

    // Modern path: NSPasteboardTypeFileURL (macOS 10.13+)
    NSDictionary *opts = @{NSPasteboardURLReadingFileURLsOnlyKey: @YES};
    NSArray<NSURL *> *urls = [sender.draggingPasteboard
        readObjectsForClasses:@[[NSURL class]] options:opts];
    for (NSURL *url in urls) if (url.isFileURL) [paths addObject:url.path];

    // Legacy fallback: NSFilenamesPboardType (array of path strings)
    if (!paths.count) {
        NSArray *names = [sender.draggingPasteboard propertyListForType:NSFilenamesPboardType];
        if ([names isKindOfClass:[NSArray class]])
            [paths addObjectsFromArray:names];
    }

    if (paths.count && _dropHandler) { _dropHandler(paths); return YES; }
    return NO;
}

@end

// ── TabManager ───────────────────────────────────────────────────────────────
@implementation TabManager {
    NppTabBar                  *_tabBar;
    NSView                     *_contentView;
    NSMutableArray<EditorView *> *_editors;
    NSInteger                   _selectedIndex;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _editors = [NSMutableArray array];
        _selectedIndex = -1;

        _tabBar = [[NppTabBar alloc] initWithFrame:NSZeroRect];
        _tabBar.delegate = self;

        _contentView = [[NppDropView alloc] initWithFrame:NSZeroRect];
        _contentView.wantsLayer = YES;
    }
    return self;
}

#pragma mark - Public API

- (EditorView *)addNewTab {
    EditorView *editor = [[EditorView alloc] initWithFrame:_contentView.bounds];
    editor.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    [self insertEditor:editor title:editor.displayName modified:NO];
    return editor;
}

- (nullable EditorView *)openFileAtPath:(NSString *)path {
    // Focus existing tab if already open
    for (NSInteger i = 0; i < (NSInteger)_editors.count; i++) {
        if ([_editors[i].filePath isEqualToString:path]) {
            [self activateTabAtIndex:i];
            return _editors[i];
        }
    }

    EditorView *editor = [[EditorView alloc] initWithFrame:_contentView.bounds];
    editor.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    NSError *error;
    if (![editor loadFileAtPath:path error:&error]) {
        [[NSAlert alertWithError:error] runModal];
        return nil;
    }

    [self insertEditor:editor title:editor.displayName modified:NO];
    return editor;
}

- (void)closeCurrentTab {
    if (_selectedIndex >= 0) {
        [self closeEditor:_editors[_selectedIndex]];
    }
}

- (void)closeEditor:(EditorView *)editor {
    // Only prompt for unsaved changes when no clone sibling holds the shared document.
    if (editor.isModified && !editor.cloneSibling) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.messageText = [NSString stringWithFormat:@"Save changes to \"%@\"?", editor.displayName];
        alert.informativeText = @"Your changes will be lost if you don't save them.";
        // Key equivalents are assigned explicitly rather than left to AppKit.
        // AppKit does supply them, but it matches on the ENGLISH button title —
        // "Don't Save" gets ⌘D and "Cancel" gets ⎋, while a translated title
        // gets nothing at all. Setting them here keeps the keyboard path working
        // if these strings are ever localized (issue #294). The first button is
        // the default and gets Return whatever it is called, so Save needs none.
        [alert addButtonWithTitle:@"Save"];
        NSButton *dontSave = [alert addButtonWithTitle:@"Don't Save"];
        dontSave.keyEquivalent = @"d";
        dontSave.keyEquivalentModifierMask = NSEventModifierFlagCommand;
        [alert addButtonWithTitle:@"Cancel"].keyEquivalent = @"\033";
        NSModalResponse resp = [alert runModal];

        if (resp == NSAlertFirstButtonReturn) {
            if (!editor.filePath) {
                [self runSavePanelForEditor:editor completion:^(BOOL saved) {
                    if (saved) [self removeEditor:editor];
                }];
                return;
            }
            NSError *err;
            if (![editor saveError:&err]) {
                // Save failed (read-only path, full disk, encoding-inapplicable, …).
                // Surface the error and KEEP the tab — falling through to
                // removeEditor: would silently destroy the user's unsaved changes
                // even though they explicitly chose "Save".
                [[NSAlert alertWithError:err] runModal];
                return;
            }
        } else if (resp == NSAlertThirdButtonReturn) {
            return;
        }
    }
    [self removeEditor:editor];
}

- (void)evictEditor:(EditorView *)editor {
    NSInteger idx = [_editors indexOfObject:editor];
    if (idx == NSNotFound) return;
    EditorView *current = self.currentEditor;
    [editor removeFromSuperview];
    [_editors removeObjectAtIndex:idx];
    [_tabBar removeTabAtIndex:idx];
    if (_editors.count == 0) {
        _selectedIndex = -1;
    } else if (current && current != editor) {
        // A background tab left (e.g. dragged to another window): keep the
        // selection on the tab the user is looking at.
        _selectedIndex = (NSInteger)[_editors indexOfObject:current];
        [_tabBar selectTabAtIndex:_selectedIndex];
    } else {
        _selectedIndex = -1;   // the previous slot is gone; nothing to hide
        NSInteger nextIdx = MIN(idx, (NSInteger)_editors.count - 1);
        [self activateTabAtIndex:nextIdx];
    }
    [_delegate tabManager:self didCloseEditor:editor];
}

- (void)adoptEditor:(EditorView *)editor {
    [self insertEditor:editor title:editor.displayName modified:editor.isModified];
}

- (void)adoptEditor:(EditorView *)editor atIndex:(NSInteger)index {
    NSInteger idx = MAX(0, MIN(index, (NSInteger)_editors.count));
    [_editors insertObject:editor atIndex:(NSUInteger)idx];
    [_contentView addSubview:editor];
    [_tabBar insertTabWithTitle:editor.displayName modified:editor.isModified atIndex:idx];
    if (_selectedIndex >= idx) _selectedIndex++;   // keep pointing at the shown editor
    [self activateTabAtIndex:idx];
}

- (void)refreshCurrentTabTitle {
    if (_selectedIndex < 0) return;
    EditorView *editor = _editors[_selectedIndex];
    [_tabBar setTitle:editor.displayName modified:editor.isModified atIndex:_selectedIndex];
}

- (void)refreshAllTabTitles {
    for (NSInteger i = 0; i < (NSInteger)_editors.count; i++)
        [_tabBar setTitle:_editors[i].displayName modified:_editors[i].isModified atIndex:i];
}

- (void)refreshTitleForEditor:(EditorView *)editor {
    if (!editor) return;
    NSInteger idx = [_editors indexOfObject:editor];
    if (idx == NSNotFound) return;
    [_tabBar setTitle:editor.displayName modified:editor.isModified atIndex:idx];
}

- (void)selectTabAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)_editors.count) return;
    [self activateTabAtIndex:index];
}

#pragma mark - NppTabBarDelegate

- (void)tabBar:(NppTabBar *)bar didSelectTabAtIndex:(NSInteger)index {
    [self activateTabAtIndex:index];
}

- (void)tabBar:(NppTabBar *)bar didCloseTabAtIndex:(NSInteger)index {
    // NPP behavior: can't close the last tab when it's already clean and untitled,
    // unless the pane can be hidden (another pane of the window has tabs) or
    // "Exit on close the last tab" is enabled, so the app can quit.
    if (_editors.count == 1 && !_editors[0].isModified && !_editors[0].filePath &&
        ![self _mayBecomeEmpty] &&
        ![[NSUserDefaults standardUserDefaults] boolForKey:kPrefExitOnCloseLastTab]) return;
    [self closeEditor:_editors[index]];
}

- (void)tabBarDidRequestNewTab:(NppTabBar *)bar {
    // User double-clicked the empty area to the right of the last tab. Open
    // a new untitled tab in THIS tab manager — the routing is implicit
    // because each NppTabBar's delegate is the TabManager that owns it, so
    // we can never receive this for a bar that belongs to a different pane.
    [self addNewTab];
}

- (void)tabBar:(NppTabBar *)bar didMoveTabFromIndex:(NSInteger)fromIndex toIndex:(NSInteger)toIndex {
    NSInteger count = (NSInteger)_editors.count;
    if (fromIndex < 0 || fromIndex >= count ||
        toIndex < 0 || toIndex >= count ||
        fromIndex == toIndex) return;

    EditorView *movingEditor = _editors[fromIndex];
    [_editors removeObjectAtIndex:(NSUInteger)fromIndex];
    [_editors insertObject:movingEditor atIndex:(NSUInteger)toIndex];

    if (_selectedIndex == fromIndex) {
        _selectedIndex = toIndex;
    } else if (fromIndex < _selectedIndex && _selectedIndex <= toIndex) {
        _selectedIndex--;
    } else if (toIndex <= _selectedIndex && _selectedIndex < fromIndex) {
        _selectedIndex++;
    }
}

#pragma mark - Tab tear-off

- (BOOL)tabBar:(NppTabBar *)bar canReleaseTabAtIndex:(NSInteger)index
     atScreenPoint:(NSPoint)screenPoint copy:(BOOL)copy {
    if (index < 0 || index >= (NSInteger)_editors.count) return NO;
    if (![_delegate respondsToSelector:@selector(tabManager:releaseEditor:atScreenPoint:copy:)]) return NO;
    if (![_delegate respondsToSelector:@selector(tabManager:canReleaseEditor:atScreenPoint:copy:)]) return YES;
    return [_delegate tabManager:self canReleaseEditor:_editors[index] atScreenPoint:screenPoint copy:copy];
}

- (BOOL)tabBar:(NppTabBar *)bar didReleaseTabAtIndex:(NSInteger)index
     atScreenPoint:(NSPoint)screenPoint copy:(BOOL)copy {
    if (index < 0 || index >= (NSInteger)_editors.count) return NO;
    if (![_delegate respondsToSelector:@selector(tabManager:releaseEditor:atScreenPoint:copy:)]) return NO;
    return [_delegate tabManager:self releaseEditor:_editors[index] atScreenPoint:screenPoint copy:copy];
}

- (BOOL)_mayBecomeEmpty {
    return [_delegate respondsToSelector:@selector(tabManagerMayBecomeEmpty:)] &&
           [_delegate tabManagerMayBecomeEmpty:self];
}

- (void)tabBar:(NppTabBar *)bar didDropTabAtIndex:(NSInteger)index
      onTabBar:(NppTabBar *)target atIndex:(NSInteger)targetIndex copy:(BOOL)copy {
    if (index < 0 || index >= (NSInteger)_editors.count) return;
    // Every editor tab bar is owned (as its delegate) by a TabManager.
    id owner = target.delegate;
    if (![owner isKindOfClass:[TabManager class]] || owner == self) return;
    if (![_delegate respondsToSelector:@selector(tabManager:moveEditor:toTabManager:atIndex:copy:)]) return;
    [_delegate tabManager:self moveEditor:_editors[index]
             toTabManager:(TabManager *)owner atIndex:targetIndex copy:copy];
}

#pragma mark - Accessors

- (NppTabBar *)tabBar    { return _tabBar; }
- (NSView *)contentView  { return _contentView; }

- (EditorView *)currentEditor {
    if (_selectedIndex < 0 || _selectedIndex >= (NSInteger)_editors.count) return nil;
    return _editors[_selectedIndex];
}

- (NSArray<EditorView *> *)allEditors { return [_editors copy]; }

#pragma mark - Private

- (void)insertEditor:(EditorView *)editor title:(NSString *)title modified:(BOOL)modified {
    [_editors addObject:editor];
    [_contentView addSubview:editor];
    [_tabBar addTabWithTitle:title modified:modified];
    [self activateTabAtIndex:(NSInteger)_editors.count - 1];
}

- (void)activateTabAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)_editors.count) return;

    // Hide previously active editor
    if (_selectedIndex >= 0 && _selectedIndex < (NSInteger)_editors.count) {
        _editors[_selectedIndex].hidden = YES;
    }

    _selectedIndex = index;
    EditorView *editor = _editors[index];
    editor.hidden = NO;
    editor.frame = _contentView.bounds;
    [_tabBar selectTabAtIndex:index];
    [_contentView setNeedsLayout:YES];

    [_delegate tabManager:self didSelectEditor:editor];
}

- (void)removeEditor:(EditorView *)editor {
    NSInteger idx = [_editors indexOfObject:editor];
    if (idx == NSNotFound) return;

    if ([_delegate respondsToSelector:@selector(tabManager:willCloseEditor:)])
        [_delegate tabManager:self willCloseEditor:editor];

    // The tab is going away for good: every caller has already saved it or the
    // user chose "Don't Save". Its backup used to linger until the next session
    // prune; now that launch recovers unreferenced backups as orphans, a
    // lingering one would bring the discarded text back after a crash. (Moving
    // a tab between views goes through -evictEditor:, not here.)
    //
    // A clone sibling that stays open shares this document, so the text is not
    // discarded. If the sibling has no backup of its own yet (its first tick has
    // not run), hand it this one instead of deleting the only copy.
    EditorView *sibling = editor.cloneSibling;
    if (sibling && editor.backupFilePath.length && !sibling.backupFilePath.length) {
        sibling.backupFilePath = editor.backupFilePath;
        editor.backupFilePath = nil;
    } else {
        [editor discardBackup];
    }

    // The tab that stays selected when a background tab closes.
    EditorView *current = self.currentEditor;
    if (current == editor) current = nil;

    // Unregister file presenter so the EditorView can be deallocated.
    // (NSFileCoordinator holds a strong ref to registered presenters.)
    [editor prepareForClose];
    [editor removeFromSuperview];
    [_editors removeObjectAtIndex:idx];
    [_tabBar removeTabAtIndex:idx];

    // Keep at least one tab, unless the owner hides this pane instead (Windows
    // Notepad++ hides a view whose last tab closes while the other has tabs),
    // or "Exit on close the last tab" is enabled and the delegate handles the
    // exit (e.g. by closing the window).
    if (_editors.count == 0) {
        if ([self _mayBecomeEmpty]) {
            _selectedIndex = -1;
            [_delegate tabManager:self didCloseEditor:editor];
            if ([_delegate respondsToSelector:@selector(tabManagerDidBecomeEmpty:)])
                [_delegate tabManagerDidBecomeEmpty:self];
            return;
        }
        BOOL exitOnLast = [[NSUserDefaults standardUserDefaults] boolForKey:kPrefExitOnCloseLastTab];
        if (exitOnLast &&
            [_delegate respondsToSelector:@selector(tabManagerShouldExitOnLastTabClose:)] &&
            [_delegate tabManagerShouldExitOnLastTabClose:self]) {
            // Delegate took over (will close the window / quit the app).
            // Still notify didCloseEditor so observers can update.
            [_delegate tabManager:self didCloseEditor:editor];
            return;
        }
        [self addNewTab];
        return;
    }

    // Closing a background tab keeps the current one, as on Windows. Only
    // the index shifts, so the tab is re-selected without activating it again.
    NSUInteger currentIdx = current ? [_editors indexOfObjectIdenticalTo:current] : NSNotFound;
    if (currentIdx != NSNotFound) {
        _selectedIndex = (NSInteger)currentIdx;
        [_tabBar selectTabAtIndex:_selectedIndex];
        [_delegate tabManager:self didCloseEditor:editor];
        return;
    }

    NSInteger nextIdx = MIN(idx, (NSInteger)_editors.count - 1);
    [self activateTabAtIndex:nextIdx];
    [_delegate tabManager:self didCloseEditor:editor];
}

- (void)swapEditorAtIndex:(NSInteger)a withIndex:(NSInteger)b {
    NSInteger count = (NSInteger)_editors.count;
    if (a < 0 || a >= count || b < 0 || b >= count || a == b) return;

    // Swap in the editors array
    [_editors exchangeObjectAtIndex:(NSUInteger)a withObjectAtIndex:(NSUInteger)b];

    // Swap in the tab bar
    [_tabBar swapTabAtIndex:a withIndex:b];

    // Selection follows the originally selected tab
    if (_selectedIndex == a) {
        _selectedIndex = b;
        [_tabBar selectTabAtIndex:b];
    } else if (_selectedIndex == b) {
        _selectedIndex = a;
        [_tabBar selectTabAtIndex:a];
    }
}

- (void)reorderEditors:(NSArray<EditorView *> *)orderedEditors {
    if (orderedEditors.count != _editors.count) return;

    EditorView *current = self.currentEditor;

    // Save pinned state keyed by editor identity before rebuilding.
    NSMutableDictionary<NSValue *, NSNumber *> *pinnedMap = [NSMutableDictionary dictionary];
    for (NSInteger i = 0; i < (NSInteger)_editors.count; i++) {
        NSValue *key = [NSValue valueWithNonretainedObject:_editors[i]];
        pinnedMap[key] = @([_tabBar isTabPinnedAtIndex:i]);
    }

    // Replace _editors with the sorted order.
    [_editors removeAllObjects];
    [_editors addObjectsFromArray:orderedEditors];

    // Rebuild the tab bar: remove all items then re-add in new order.
    while (_tabBar.tabCount > 0) [_tabBar removeTabAtIndex:0];
    for (NSInteger i = 0; i < (NSInteger)_editors.count; i++) {
        EditorView *ed = _editors[i];
        [_tabBar addTabWithTitle:ed.displayName modified:ed.isModified];
        NSValue *key = [NSValue valueWithNonretainedObject:ed];
        if ([pinnedMap[key] boolValue])
            [_tabBar pinTabAtIndex:i toggle:YES];
    }

    // Restore the previously active editor.
    NSInteger newSel = [_editors indexOfObject:current];
    if (newSel == NSNotFound) newSel = 0;
    _selectedIndex = -1;
    [self activateTabAtIndex:newSel];
}

- (void)runSavePanelForEditor:(EditorView *)editor completion:(void(^)(BOOL))completion {
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.nameFieldStringValue = editor.suggestedSaveName;
    [panel beginWithCompletionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK) {
            NSError *err;
            // Report the ACTUAL write result, not just that the panel was
            // confirmed. completion(YES) tells the close path it may discard the
            // buffer, so reporting success on a failed write loses the content.
            BOOL saved = [editor saveToPath:panel.URL.path error:&err];
            if (!saved) [[NSAlert alertWithError:err] runModal];
            [self refreshAllTabTitles];
            if (completion) completion(saved);
        } else {
            if (completion) completion(NO);
        }
    }];
}

@end
