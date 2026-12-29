import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:speeddial_protocol/speeddial_protocol.dart';

import '../../scope.dart';
import '../../state/projects_store.dart';
import '../../state/settings_store.dart';
import '../buddy/buddy_color.dart';
import '../buddy/buddy_config_page.dart';
import '../buddy/buddy_status_glyph.dart';
import '../connection_status_indicator.dart';
import '../segmented_tab_bar.dart';
import '../toast.dart';
import 'inbox_tab.dart';
import 'new_session_sheet.dart';
import 'session_list.dart';
import 'selected_item_scroll_view.dart';
import 'session_search_dialog.dart';
import '../settings/environment_page.dart';
import '../settings/archive_page.dart';
import '../settings/daemon_settings_page.dart';
import '../settings/embedded_daemon_page.dart';
import '../settings/harnesses_page.dart';
import '../settings/mcp_settings_page.dart';
import '../settings/push_settings_page.dart';

/// Sessions and Inbox tabs inside the wide-layout rail or narrow drawer.
class LeftRail extends StatefulWidget {
  const LeftRail({super.key, this.onSessionCreated});

  final VoidCallback? onSessionCreated;

  @override
  State<LeftRail> createState() => _LeftRailState();
}

class _LeftRailState extends State<LeftRail>
    with SingleTickerProviderStateMixin {
  late final TabController _controller;
  SettingsStore? _settings;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final SettingsStore settings = AppScope.of(context).settings;
    if (_settings == null) {
      _controller = TabController(
        length: LeftRailTab.values.length,
        initialIndex: settings.leftRailTab.index,
        vsync: this,
      )..addListener(_rememberTab);
    }
    _settings = settings;
  }

  Future<void> _rememberTab() async {
    final LeftRailTab tab = LeftRailTab.values[_controller.index];
    if (tab == _settings!.leftRailTab) return;
    try {
      await _settings!.setLeftRailTab(tab);
    } catch (_) {
      if (!mounted) return;
      showToast(
        context,
        'Could not save rail tab preference',
        tone: ToastTone.error,
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return Material(
      color: scheme.surfaceContainer,
      child: Column(
        children: <Widget>[
          SegmentedTabBar(
            controller: _controller,
            tabs: const <Widget>[
              Tab(
                key: Key('rail-tab-sessions'),
                text: 'Sessions',
                height: kSegmentedTabHeight,
              ),
              Tab(
                key: Key('rail-tab-inbox'),
                text: 'Inbox',
                height: kSegmentedTabHeight,
              ),
            ],
          ),
          Expanded(
            child: TabBarView(
              controller: _controller,
              children: <Widget>[
                _RailPage(
                  controller: _controller,
                  index: LeftRailTab.sessions.index,
                  child: _SessionsTab(
                    onSessionCreated: widget.onSessionCreated,
                  ),
                ),
                _RailPage(
                  controller: _controller,
                  index: LeftRailTab.inbox.index,
                  child: InboxTab(onSessionCreated: widget.onSessionCreated),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Keeps a rail tab mounted after it is swiped away, so swiping back does not
/// rebuild it (and the Inbox does not refetch every daemon) mid-drag. Tickers
/// pause while the page is fully out of view.
class _RailPage extends StatefulWidget {
  const _RailPage({
    required this.controller,
    required this.index,
    required this.child,
  });

  final TabController controller;
  final int index;
  final Widget child;

  @override
  State<_RailPage> createState() => _RailPageState();
}

class _RailPageState extends State<_RailPage>
    with AutomaticKeepAliveClientMixin {
  late bool _visible = _computeVisible();

  @override
  bool get wantKeepAlive => true;

  bool _computeVisible() =>
      (widget.controller.animation!.value - widget.index).abs() < 1.0;

  void _update() {
    final bool visible = _computeVisible();
    if (visible != _visible) setState(() => _visible = visible);
  }

  @override
  void initState() {
    super.initState();
    widget.controller.animation!.addListener(_update);
  }

  @override
  void didUpdateWidget(_RailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.animation!.removeListener(_update);
      widget.controller.animation!.addListener(_update);
    }
    _visible = _computeVisible();
  }

  @override
  void dispose() {
    widget.controller.animation!.removeListener(_update);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return TickerMode(enabled: _visible, child: widget.child);
  }
}

/// Configured daemons and the selected daemon's project/session hierarchy.
class _SessionsTab extends StatelessWidget {
  const _SessionsTab({this.onSessionCreated});

  final VoidCallback? onSessionCreated;

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.connections,
        data.selection,
      ]),
      builder: (BuildContext context, Widget? _) {
        final List<DaemonEndpoint> endpoints = data.connections.endpoints;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      'Daemons',
                      style: Theme.of(context).textTheme.labelMedium
                          ?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  ),
                  IconButton(
                    key: const Key('add-daemon'),
                    tooltip: 'Add daemon',
                    icon: const Icon(Icons.add, size: 18),
                    onPressed: () => _showAddDaemonDialog(context),
                  ),
                  // Embedded in-process daemon settings (desktop). Lives
                  // here, not on the endpoint tile, so it stays reachable
                  // even when the daemon failed to start at boot.
                  if (data.localDaemon != null)
                    IconButton(
                      key: const Key('embedded-daemon-settings'),
                      tooltip: 'Built-in daemon settings',
                      icon: const Icon(Icons.settings_outlined, size: 18),
                      onPressed: () => _showEmbeddedSettings(context),
                    ),
                ],
              ),
            ),
            if (endpoints.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: Text(
                  'No daemons yet',
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 232),
                child: SelectedItemScrollView(
                  selectedIndex: endpoints.indexWhere(
                    (DaemonEndpoint endpoint) =>
                        endpoint.id == data.selection.selectedDaemonId,
                  ),
                  itemLabel: 'daemon',
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  itemCount: endpoints.length,
                  itemBuilder:
                      (BuildContext context, int index, bool selected) {
                        final DaemonEndpoint endpoint = endpoints[index];
                        return RailSelectionTarget(
                          selected: selected,
                          child: _EndpointTile(
                            endpoint: endpoint,
                            status: data.connections.statusOf(endpoint.id),
                            disabled: data.connections.isDisabled(endpoint.id),
                            selected:
                                data.selection.selectedDaemonId == endpoint.id,
                            onTap: () => _selectDaemon(context, endpoint),
                            onToggleDisabled: () =>
                                _toggleDisabled(context, endpoint),
                            onRetry: () => data.reconnect(endpoint.id),
                            onMcpServers: () =>
                                _showMcpServers(context, endpoint),
                            onHarnesses: () =>
                                _showHarnesses(context, endpoint),
                            onEnvironment: () =>
                                _showEnvironment(context, endpoint),
                            onNotifications: () =>
                                _showNotifications(context, endpoint),
                            onSettings: () =>
                                _showDaemonSettings(context, endpoint),
                            onArchive: () => _showArchive(context, endpoint),
                            onEdit: () => _showDaemonDialog(context, endpoint),
                            onRemove: () => _removeDaemon(context, endpoint),
                          ),
                        );
                      },
                ),
              ),
            const Divider(height: 1),
            _BuddiesSection(onBuddySelected: onSessionCreated),
            const Divider(height: 1),
            Expanded(child: _ProjectTree(onSessionCreated: onSessionCreated)),
          ],
        );
      },
    );
  }

  /// Selects [endpoint] and loads its projects/sessions. Failures surface
  /// through the stores (`ProjectsStore.lastError`); selection stays so the
  /// user can retry or switch away.
  static Future<void> _selectDaemon(
    BuildContext context,
    DaemonEndpoint endpoint,
  ) async {
    final AppData data = AppScope.of(context);
    data.selection.selectDaemon(endpoint.id);
    // A disabled daemon's tile still selects (the tree offers to re-enable
    // it) but has no connection to load from.
    if (data.connections.isDisabled(endpoint.id)) return;
    try {
      await data.projects.refresh(endpoint.id);
      await data.sessions.refresh(endpoint.id);
      await data.buddies.refresh(endpoint.id);
    } on Object catch (e) {
      // Unregistered daemons (e.g. freshly added, not yet wired up) surface
      // here; the stores keep their own errors, the rail stays usable.
      debugPrint('LeftRail: failed to load projects for ${endpoint.id}: $e');
    }
  }

  /// Disables or re-enables [endpoint]. Disabling only affects this app: it
  /// closes the connection and hides the daemon's sessions; the daemon keeps
  /// running. A disabled selected daemon hands the selection to the first
  /// enabled one, and re-enabling selects it again.
  static Future<void> _toggleDisabled(
    BuildContext context,
    DaemonEndpoint endpoint,
  ) async {
    final AppData data = AppScope.of(context);
    final bool disable = !data.connections.isDisabled(endpoint.id);
    if (disable && data.selection.selectedDaemonId == endpoint.id) {
      // Clear first: the panes key off the selected daemon, whose client is
      // about to close.
      data.selection.selectDaemon(null);
    }
    await data.connections.setDisabled(endpoint.id, disable);
    if (!context.mounted) return;
    if (disable) {
      final DaemonEndpoint? next = data.selection.selectedDaemonId == null
          ? data.connections.activeEndpoints.firstOrNull
          : null;
      if (next != null) await _selectDaemon(context, next);
    } else {
      await _selectDaemon(context, endpoint);
    }
  }

  Future<void> _showAddDaemonDialog(BuildContext context) =>
      _showDaemonDialog(context, null);

  /// Shows the add/edit dialog; [existing] prefills the fields and switches
  /// the submit path to [ConnectionsStore.updateEndpoint].
  Future<void> _showDaemonDialog(
    BuildContext context, [
    DaemonEndpoint? existing,
  ]) {
    // Resolve the store graph on the rail's context; the dialog route's own
    // context sits above [AppScope], so AppScope.of must not run in it.
    final ConnectionsStore connections = AppScope.of(context).connections;
    return showDaemonDialog(
      context,
      connections: connections,
      existing: existing,
    );
  }

  Future<void> _showMcpServers(BuildContext context, DaemonEndpoint endpoint) {
    final AppData data = AppScope.of(context);
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => AppScope(
          data: data,
          child: McpSettingsPage(
            daemonId: endpoint.id,
            daemonName: endpoint.name,
          ),
        ),
      ),
    );
  }

  Future<void> _showHarnesses(BuildContext context, DaemonEndpoint endpoint) {
    final AppData data = AppScope.of(context);
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => AppScope(
          data: data,
          child: HarnessesPage(
            daemonId: endpoint.id,
            daemonName: endpoint.name,
          ),
        ),
      ),
    );
  }

  Future<void> _showEnvironment(BuildContext context, DaemonEndpoint endpoint) {
    final AppData data = AppScope.of(context);
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => AppScope(
          data: data,
          child: EnvironmentPage(
            daemonId: endpoint.id,
            daemonName: endpoint.name,
          ),
        ),
      ),
    );
  }

  Future<void> _showNotifications(
    BuildContext context,
    DaemonEndpoint endpoint,
  ) {
    final AppData data = AppScope.of(context);
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => AppScope(
          data: data,
          child: PushSettingsPage(
            daemonId: endpoint.id,
            daemonName: endpoint.name,
          ),
        ),
      ),
    );
  }

  Future<void> _showDaemonSettings(
    BuildContext context,
    DaemonEndpoint endpoint,
  ) {
    final AppData data = AppScope.of(context);
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => AppScope(
          data: data,
          child: DaemonSettingsPage(
            daemonId: endpoint.id,
            daemonName: endpoint.name,
          ),
        ),
      ),
    );
  }

  Future<void> _showArchive(BuildContext context, DaemonEndpoint endpoint) {
    final AppData data = AppScope.of(context);
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => AppScope(
          data: data,
          child: ArchivePage(daemonId: endpoint.id, daemonName: endpoint.name),
        ),
      ),
    );
  }

  Future<void> _removeDaemon(
    BuildContext context,
    DaemonEndpoint endpoint,
  ) async {
    final AppData data = AppScope.of(context);
    final bool confirmed =
        await showDialog<bool>(
          context: context,
          builder: (BuildContext context) => AlertDialog(
            title: const Text('Remove daemon'),
            content: Text(
              'Remove "${endpoint.name}" (${endpoint.displayAddress})? Its '
              'sessions and projects stay on the daemon.',
            ),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                key: const Key('daemon-remove-confirm'),
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Remove'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed) return;
    // Clearing the selection first: the panes key off the selected daemon
    // id, which is about to lose its client.
    if (data.selection.selectedDaemonId == endpoint.id) {
      data.selection.selectedSessionId = null;
      data.selection.selectedProjectId = null;
      data.selection.selectedDaemonId = null;
    }
    await data.connections.removeEndpoint(endpoint.id);
  }

  Future<void> _showEmbeddedSettings(BuildContext context) {
    final AppData data = AppScope.of(context);
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => AppScope(
          data: data,
          child: EmbeddedDaemonPage(initial: data.embeddedDaemon.config),
        ),
      ),
    );
  }
}

/// Projects and sessions of the selected daemon, or an empty-state hint.
///
/// Subscribes to selection, projects and sessions itself so it stays live
/// even though the rail constructs it `const`.
class _ProjectTree extends StatelessWidget {
  const _ProjectTree({this.onSessionCreated});

  final VoidCallback? onSessionCreated;

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final TextTheme textTheme = Theme.of(context).textTheme;
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.connections,
        data.selection,
        data.projects,
        data.sessions,
        data.settings,
      ]),
      builder: (BuildContext context, Widget? _) {
        final String? daemonId = data.selection.selectedDaemonId;
        if (daemonId == null) {
          return Center(
            child: Text(
              'Add a daemon to begin',
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
          );
        }
        if (data.connections.isDisabled(daemonId)) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  Icons.pause_circle_outline,
                  size: 28,
                  color: scheme.onSurfaceVariant,
                ),
                const SizedBox(height: 8),
                Text(
                  'This daemon is disabled',
                  style: textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 8),
                TextButton(
                  key: const Key('enable-daemon'),
                  onPressed: () async {
                    await data.connections.setDisabled(daemonId, false);
                    try {
                      await data.projects.refresh(daemonId);
                      await data.sessions.refresh(daemonId);
                    } on Object catch (e) {
                      debugPrint('LeftRail: failed to load $daemonId: $e');
                    }
                  },
                  child: const Text('Enable'),
                ),
              ],
            ),
          );
        }

        final List<Project> projects = data.projects.projectsFor(daemonId);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(left: 16, right: 4, top: 8),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      'Projects',
                      style: textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const Key('filter-buddy-sessions'),
                    tooltip: data.settings.hideBuddySessions
                        ? 'Show Buddy sessions'
                        : 'Hide Buddy sessions',
                    icon: Icon(
                      data.settings.hideBuddySessions
                          ? Icons.visibility_off_outlined
                          : Icons.auto_awesome_outlined,
                      size: 17,
                      color: data.settings.hideBuddySessions
                          ? scheme.tertiary
                          : null,
                    ),
                    visualDensity: VisualDensity.compact,
                    onPressed: () {
                      data.settings.setHideBuddySessions(
                        !data.settings.hideBuddySessions,
                      );
                    },
                  ),
                  IconButton(
                    key: const Key('search-sessions'),
                    tooltip: 'Search sessions',
                    icon: const Icon(Icons.search, size: 18),
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        _showSessionSearch(context, data, daemonId),
                  ),
                  IconButton(
                    key: const Key('add-project'),
                    tooltip: 'Add project',
                    icon: const Icon(
                      Icons.create_new_folder_outlined,
                      size: 18,
                    ),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _showAddProjectDialog(context, daemonId),
                  ),
                ],
              ),
            ),
            // Only the first load shows a spinner. A refresh (the Inbox runs
            // one per daemon) keeps the loaded tree mounted; swapping it for a
            // spinner would collapse and re-expand every project.
            if (data.projects.isLoading(daemonId) &&
                !data.projects.hasLoaded(daemonId))
              const Expanded(child: Center(child: CircularProgressIndicator()))
            else if (projects.isEmpty)
              Expanded(
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      if (data.projects.lastError != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(24, 0, 24, 6),
                          child: Text(
                            _errorText(data.projects.lastError!),
                            textAlign: TextAlign.center,
                            style: textTheme.bodySmall?.copyWith(
                              color: scheme.error,
                            ),
                          ),
                        ),
                      Text(
                        'No projects yet',
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              )
            else
              Expanded(
                child: SelectedItemScrollView(
                  selectedIndex: projects.indexWhere(
                    (Project project) =>
                        project.id == data.selection.selectedProjectId,
                  ),
                  itemLabel: data.selection.selectedSessionId == null
                      ? 'project'
                      : 'session',
                  padding: EdgeInsets.only(
                    bottom: 8 + MediaQuery.viewPaddingOf(context).bottom,
                  ),
                  itemCount: projects.length,
                  itemBuilder:
                      (BuildContext context, int index, bool selected) {
                        final Project project = projects[index];
                        return _ProjectTile(
                          key: ValueKey<String>(
                            'project-$daemonId-${project.id}',
                          ),
                          project: project,
                          daemonId: daemonId,
                          trackSelection: selected,
                          onSessionCreated: onSessionCreated,
                        );
                      },
                ),
              ),
          ],
        );
      },
    );
  }

  Future<void> _showSessionSearch(
    BuildContext context,
    AppData data,
    String daemonId,
  ) async {
    final String daemonName =
        data.connections.endpoints
            .where((DaemonEndpoint endpoint) => endpoint.id == daemonId)
            .firstOrNull
            ?.name ??
        daemonId;
    final SessionSearchResult? result = await showDialog<SessionSearchResult>(
      context: context,
      builder: (BuildContext context) => SessionSearchDialog(
        client: data.clientFor(daemonId),
        daemonName: daemonName,
        restoreSession: (String sessionId) =>
            data.sessions.archive(daemonId, sessionId, false),
      ),
    );
    if (result == null || !context.mounted) return;
    data.sessions.rememberSearchResult(daemonId, result.session);
    data.selection.selectSession(
      daemonId: daemonId,
      projectId: result.session.projectId,
      sessionId: result.session.id,
    );
    final ScaffoldState? scaffold = Scaffold.maybeOf(context);
    if (scaffold != null && scaffold.isDrawerOpen) scaffold.closeDrawer();
  }
}

String _errorText(Object error) {
  if (error is DaemonError) return error.message;
  if (error is String) return error;
  return error.toString();
}

/// One expandable project row: name/path, new-session action, remove menu,
/// and the session list as its expanded children. Expands whenever the rail
/// selects this project (or the user expands it, which selects it).
///
/// Stateful (instead of forcing a remount via a selection-derived key) so
/// selecting a project expands in place without recreating the session rows.
class _ProjectTile extends StatefulWidget {
  const _ProjectTile({
    super.key,
    required this.project,
    required this.daemonId,
    this.onSessionCreated,
    this.trackSelection = false,
  });

  final bool trackSelection;
  final Project project;
  final String daemonId;
  final VoidCallback? onSessionCreated;

  @override
  State<_ProjectTile> createState() => _ProjectTileState();
}

class _ProjectTileState extends State<_ProjectTile> {
  final ExpansibleController _controller = ExpansibleController();
  AppData? _data;

  Project get project => widget.project;
  String get daemonId => widget.daemonId;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final AppData data = AppScope.of(context);
    if (!identical(_data, data)) {
      _data?.selection.removeListener(_onSelectionChanged);
      // A freshly mounted selected tile starts open. Expanding it a frame
      // later would animate it open on every remount (drawer open, reload).
      if (_data == null && data.selection.selectedProjectId == project.id) {
        _controller.expand();
      }
      _data = data;
      // Selection is a plain store notification, not an inherited-widget
      // change, so react to it directly.
      data.selection.addListener(_onSelectionChanged);
    }
    _scheduleSelectionSync();
  }

  @override
  void dispose() {
    _data?.selection.removeListener(_onSelectionChanged);
    _controller.dispose();
    super.dispose();
  }

  void _onSelectionChanged() => _scheduleSelectionSync();

  /// Mirrors the previous remount-per-selection semantics: the selected
  /// project is expanded, any other project is collapsed. Deferred past the
  /// build phase because [ExpansibleController.expand] may rebuild the tile.
  void _scheduleSelectionSync() {
    if (!mounted) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final AppData? data = _data;
      if (data == null) return;
      final String? selected = data.selection.selectedProjectId;
      if (selected == project.id) {
        if (!_controller.isExpanded) _controller.expand();
      } else if (selected != null && _controller.isExpanded) {
        _controller.collapse();
      }
    });
  }

  Future<void> _showNewSessionSheet(BuildContext context) async {
    // Resolve the store graph on the rail's context; the sheet route's own
    // context sits above [AppScope], so AppScope.of must not run in it.
    final AppData data = AppScope.of(context);
    bool created = false;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (BuildContext context) => Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: NewSessionSheet(
          data: data,
          daemonId: daemonId,
          projectId: project.id,
          onCreated: () => created = true,
        ),
      ),
    );
    if (mounted && created) widget.onSessionCreated?.call();
  }

  Future<void> _removeProject(BuildContext context) async {
    final AppData data = AppScope.of(context);
    final bool confirmed =
        await showDialog<bool>(
          context: context,
          builder: (BuildContext context) => AlertDialog(
            title: const Text('Remove project'),
            content: Text('Remove "${project.name}" from this daemon?'),
            actions: <Widget>[
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                key: const Key('project-remove-confirm'),
                style: FilledButton.styleFrom(
                  backgroundColor: Theme.of(context).colorScheme.error,
                ),
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Remove'),
              ),
            ],
          ),
        ) ??
        false;
    if (!confirmed) return;
    await data.projects.remove(daemonId, project.id);
    if (data.selection.selectedProjectId == project.id) {
      data.selection.selectedProjectId = null;
      data.selection.selectedSessionId = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final TextTheme textTheme = Theme.of(context).textTheme;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final List<Session> allProjectSessions = data.sessions.sessionsFor(
      project.id,
      daemonId: daemonId,
    );
    final bool hideBuddy = data.settings.hideBuddySessions;
    final List<Session> sessions = hideBuddy
        ? allProjectSessions
              .where((Session s) => !s.isBuddySession)
              .toList(growable: false)
        : allProjectSessions;
    final int hiddenBuddyCount = allProjectSessions.length - sessions.length;

    return ListenableBuilder(
      listenable: _controller,
      builder: (BuildContext context, Widget? _) {
        final bool hasSelectedSession =
            _controller.isExpanded &&
            sessions.any(
              (Session session) =>
                  session.id == data.selection.selectedSessionId,
            );
        return Material(
          type: MaterialType.transparency,
          child: ExpansionTile(
            key: ValueKey<String>('project-$daemonId-${project.id}'),
            controller: _controller,
            tilePadding: const EdgeInsets.only(left: 8, right: 4),
            childrenPadding: const EdgeInsets.only(bottom: 4),
            shape: const Border(),
            collapsedShape: const Border(),
            title: RailSelectionTarget(
              selected: widget.trackSelection && !hasSelectedSession,
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      project.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  IconButton(
                    key: ValueKey<String>('new-session-${project.id}'),
                    tooltip: 'New session',
                    icon: const Icon(Icons.add_comment_outlined, size: 18),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _showNewSessionSheet(context),
                  ),
                  PopupMenuButton<_ProjectAction>(
                    tooltip: 'Project actions',
                    icon: const Icon(Icons.more_vert, size: 18),
                    onSelected: (_ProjectAction action) {
                      switch (action) {
                        case _ProjectAction.remove:
                          _removeProject(context);
                      }
                    },
                    itemBuilder: (BuildContext context) =>
                        const <PopupMenuEntry<_ProjectAction>>[
                          PopupMenuItem<_ProjectAction>(
                            value: _ProjectAction.remove,
                            child: Text('Remove'),
                          ),
                        ],
                  ),
                ],
              ),
            ),
            subtitle: Text(
              project.path,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodySmall?.copyWith(
                color: scheme.onSurfaceVariant,
              ),
            ),
            onExpansionChanged: (bool expanded) {
              if (expanded) {
                data.selection.selectedProjectId = project.id;
                // Fetch the git badges for this project's sessions. Fires for
                // selection-driven expansion too (ExpansibleController.expand
                // routes through onExpansionChanged), so this is the single kick.
                data.git.refreshSessionSummaries(daemonId, project.id);
              }
            },
            children: <Widget>[
              if (sessions.isEmpty && hiddenBuddyCount > 0)
                Padding(
                  padding: const EdgeInsets.fromLTRB(28, 4, 16, 8),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '$hiddenBuddyCount Buddy '
                      '${hiddenBuddyCount == 1 ? 'session' : 'sessions'} hidden',
                      style: textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                )
              else
                SessionList(
                  sessions: sessions,
                  trackSelection: hasSelectedSession && widget.trackSelection,
                  daemonId: daemonId,
                  projectId: project.id,
                ),
            ],
          ),
        );
      },
    );
  }
}

enum _ProjectAction { remove }

/// Prompts for an absolute path and adds the project to the daemon.
Future<void> _showAddProjectDialog(BuildContext context, String daemonId) {
  // Resolve the store on the rail's context; the dialog route's own context
  // sits above [AppScope], so AppScope.of must not run in it.
  final ProjectsStore projects = AppScope.of(context).projects;
  return showDialog<void>(
    context: context,
    builder: (BuildContext context) =>
        _AddProjectDialog(projects: projects, daemonId: daemonId),
  );
}

class _AddProjectDialog extends StatefulWidget {
  const _AddProjectDialog({required this.projects, required this.daemonId});

  final ProjectsStore projects;
  final String daemonId;

  @override
  State<_AddProjectDialog> createState() => _AddProjectDialogState();
}

class _AddProjectDialogState extends State<_AddProjectDialog> {
  final TextEditingController _path = TextEditingController();

  @override
  void dispose() {
    _path.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final String path = _path.text.trim();
    if (path.isEmpty) return;
    await widget.projects.add(widget.daemonId, path);
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Add project'),
      content: TextField(
        key: const Key('add-project-path'),
        controller: _path,
        autofocus: true,
        onSubmitted: (String _) => _submit(),
        decoration: const InputDecoration(
          labelText: 'Absolute path',
          hintText: '/home/user/code/my-project or ~/code/my-project',
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('add-project-submit'),
          onPressed: _submit,
          child: const Text('Add'),
        ),
      ],
    );
  }
}

/// Menu entries on a daemon endpoint tile.
enum _EndpointAction {
  toggleDisabled,
  retry,
  mcpServers,
  harnesses,
  environment,
  notifications,
  settings,
  archive,
  edit,
  remove,
}

class _EndpointTile extends StatelessWidget {
  const _EndpointTile({
    required this.endpoint,
    required this.status,
    required this.disabled,
    required this.selected,
    required this.onTap,
    required this.onToggleDisabled,
    required this.onRetry,
    required this.onMcpServers,
    required this.onHarnesses,
    required this.onEnvironment,
    required this.onNotifications,
    required this.onSettings,
    required this.onArchive,
    required this.onEdit,
    required this.onRemove,
  });

  final DaemonEndpoint endpoint;
  final ConnectionStatus status;

  /// Disabled in this app ([ConnectionsStore.setDisabled]): drawn dimmed and
  /// paused, with only enable/edit/remove on offer.
  final bool disabled;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onToggleDisabled;

  /// Resets the reconnect backoff and retries immediately ([AppData.reconnect]).
  final VoidCallback onRetry;
  final VoidCallback onEdit;
  final VoidCallback onMcpServers;
  final VoidCallback onHarnesses;
  final VoidCallback onEnvironment;
  final VoidCallback onNotifications;
  final VoidCallback onSettings;
  final VoidCallback onArchive;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final TextTheme textTheme = Theme.of(context).textTheme;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    // Retry matters while the endpoint is down or mid-retry; a connected
    // endpoint has nothing to retry.
    final bool canRetry =
        !disabled &&
        (status == ConnectionStatus.failed ||
            status == ConnectionStatus.reconnecting);
    // Embedded daemons expose configuration and retry, but not URL
    // editing/removal.
    final bool embedded = endpoint.embedded;
    return Material(
      type: MaterialType.transparency,
      child: ListTile(
        dense: true,
        leading: SizedBox(
          width: 24,
          height: 24,
          child: Center(
            child: disabled
                ? Icon(
                    Icons.pause_circle_outline,
                    key: Key('endpoint-disabled-${endpoint.id}'),
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  )
                : ConnectionStatusIndicator(status: status),
          ),
        ),
        title: Text(
          endpoint.name,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: disabled
              ? textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant)
              : textTheme.bodyMedium,
        ),
        subtitle: Text(
          disabled
              ? 'Disabled · ${endpoint.displayAddress}'
              : endpoint.displayAddress,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
        trailing: PopupMenuButton<_EndpointAction>(
          key: Key('endpoint-actions-${endpoint.id}'),
          tooltip: 'Daemon actions',
          icon: const Icon(Icons.more_vert, size: 18),
          itemBuilder: (BuildContext context) =>
              <PopupMenuEntry<_EndpointAction>>[
                PopupMenuItem<_EndpointAction>(
                  key: const Key('endpoint-action-toggle-disabled'),
                  value: _EndpointAction.toggleDisabled,
                  child: Text(disabled ? 'Enable' : 'Disable'),
                ),
                if (!disabled) ...<PopupMenuEntry<_EndpointAction>>[
                  const PopupMenuItem<_EndpointAction>(
                    key: Key('endpoint-action-mcp-servers'),
                    value: _EndpointAction.mcpServers,
                    child: Text('MCP servers'),
                  ),
                  const PopupMenuItem<_EndpointAction>(
                    key: Key('endpoint-action-harnesses'),
                    value: _EndpointAction.harnesses,
                    child: Text('Harnesses'),
                  ),
                  const PopupMenuItem<_EndpointAction>(
                    key: Key('endpoint-action-environment'),
                    value: _EndpointAction.environment,
                    child: Text('Environment'),
                  ),
                  const PopupMenuItem<_EndpointAction>(
                    key: Key('endpoint-action-notifications'),
                    value: _EndpointAction.notifications,
                    child: Text('Notifications'),
                  ),
                  const PopupMenuItem<_EndpointAction>(
                    key: Key('endpoint-action-settings'),
                    value: _EndpointAction.settings,
                    child: Text('Session sleep…'),
                  ),
                  const PopupMenuItem<_EndpointAction>(
                    key: Key('endpoint-action-archive'),
                    value: _EndpointAction.archive,
                    child: Text('Clear archive…'),
                  ),
                ],
                if (canRetry)
                  const PopupMenuItem<_EndpointAction>(
                    key: Key('endpoint-action-retry'),
                    value: _EndpointAction.retry,
                    child: Text('Retry now'),
                  ),
                if (!embedded)
                  const PopupMenuItem<_EndpointAction>(
                    value: _EndpointAction.edit,
                    child: Text('Edit'),
                  ),
                if (!embedded)
                  const PopupMenuItem<_EndpointAction>(
                    value: _EndpointAction.remove,
                    child: Text('Remove'),
                  ),
              ],
          onSelected: (_EndpointAction action) => switch (action) {
            _EndpointAction.toggleDisabled => onToggleDisabled(),
            _EndpointAction.retry => onRetry(),
            _EndpointAction.mcpServers => onMcpServers(),
            _EndpointAction.harnesses => onHarnesses(),
            _EndpointAction.environment => onEnvironment(),
            _EndpointAction.notifications => onNotifications(),
            _EndpointAction.settings => onSettings(),
            _EndpointAction.archive => onArchive(),
            _EndpointAction.edit => onEdit(),
            _EndpointAction.remove => onRemove(),
          },
        ),
        selected: selected,
        selectedTileColor: scheme.surfaceContainerHighest,
        onTap: onTap,
      ),
    );
  }
}

/// Opens the add-or-edit daemon dialog. Also used by deep-link QR pairing
/// (`speeddial://relay?...`) with [initialRelay] prefilled for confirmation.
Future<void> showDaemonDialog(
  BuildContext context, {
  required ConnectionsStore connections,
  DaemonEndpoint? existing,
  RelayPairingLink? initialRelay,
}) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext context) => _DaemonDialog(
      connections: connections,
      existing: existing,
      initialRelay: initialRelay,
    ),
  );
}

enum _DaemonConnectionMode { direct, relay }

/// Add-or-edit daemon dialog: with [existing] set, the fields are prefilled
/// and submitting updates the endpoint in place.
class _DaemonDialog extends StatefulWidget {
  const _DaemonDialog({
    required this.connections,
    this.existing,
    this.initialRelay,
  });

  final ConnectionsStore connections;

  /// The endpoint being edited; null for "add".
  final DaemonEndpoint? existing;

  /// Optional scanned/opened relay pairing link to prefill the dialog.
  final RelayPairingLink? initialRelay;

  @override
  State<_DaemonDialog> createState() => _DaemonDialogState();
}

class _DaemonDialogState extends State<_DaemonDialog> {
  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  final TextEditingController _name = TextEditingController();
  final TextEditingController _url = TextEditingController();
  final TextEditingController _token = TextEditingController();
  _DaemonConnectionMode _mode = _DaemonConnectionMode.direct;
  bool _submitting = false;

  @override
  void initState() {
    super.initState();
    final DaemonEndpoint? existing = widget.existing;
    final RelayPairingLink? initialRelay = widget.initialRelay;
    if (existing != null) {
      _name.text = existing.name;
      if (existing.isRelay) {
        _mode = _DaemonConnectionMode.relay;
        _url.text = existing.relayAddress?.copyableId ?? existing.url;
      } else {
        _mode = _DaemonConnectionMode.direct;
        _url.text = existing.url;
      }
      _token.text = existing.token;
    } else if (initialRelay != null) {
      _mode = _DaemonConnectionMode.relay;
      _url.text = initialRelay.address.copyableId;
      if (initialRelay.name != null) _name.text = initialRelay.name!;
      if (initialRelay.token != null) _token.text = initialRelay.token!;
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  void _handleAddressChanged(String value) {
    final RelayPairingLink? parsed = RelayPairingLink.tryParse(value);
    if (parsed == null) return;
    bool changed = false;
    if (_mode != _DaemonConnectionMode.relay) {
      _mode = _DaemonConnectionMode.relay;
      changed = true;
    }
    if (_name.text.trim().isEmpty && parsed.name != null) {
      _name.text = parsed.name!;
      changed = true;
    }
    if (_token.text.trim().isEmpty && parsed.token != null) {
      _token.text = parsed.token!;
      changed = true;
    }
    if (changed) setState(() {});
  }

  Future<void> _pasteRelayInput() async {
    final ClipboardData? clip = await Clipboard.getData(Clipboard.kTextPlain);
    final String text = clip?.text?.trim() ?? '';
    if (text.isEmpty || !mounted) return;
    _url.text = text;
    _handleAddressChanged(text);
  }

  Future<void> _submit() async {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    final String rawInput = _url.text.trim();
    final RelayPairingLink? relay = RelayPairingLink.tryParse(rawInput);
    final String url = relay != null
        ? relay.address.toEndpointUri().toString()
        : rawInput;
    final String tokenText = _token.text.trim().isNotEmpty
        ? _token.text.trim()
        : (relay?.token ?? '');
    final String enteredName = _name.text.trim();
    final String name = enteredName.isNotEmpty
        ? enteredName
        : (relay?.name ?? relay?.address.shortId ?? rawInput);
    setState(() => _submitting = true);
    final DaemonEndpoint? existing = widget.existing;
    if (existing == null) {
      await widget.connections.addEndpoint(
        name: name,
        url: url,
        token: tokenText,
      );
    } else {
      await widget.connections.updateEndpoint(
        id: existing.id,
        name: name,
        url: url,
        token: tokenText,
      );
    }
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final bool editing = widget.existing != null;
    final bool isRelay = _mode == _DaemonConnectionMode.relay;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final TextTheme textTheme = Theme.of(context).textTheme;
    return AlertDialog(
      title: Text(editing ? 'Edit daemon' : 'Add daemon'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              SegmentedButton<_DaemonConnectionMode>(
                key: const Key('add-daemon-mode'),
                showSelectedIcon: false,
                segments: const <ButtonSegment<_DaemonConnectionMode>>[
                  ButtonSegment<_DaemonConnectionMode>(
                    value: _DaemonConnectionMode.direct,
                    label: Text('Direct'),
                    icon: Icon(Icons.lan_outlined, size: 16),
                  ),
                  ButtonSegment<_DaemonConnectionMode>(
                    value: _DaemonConnectionMode.relay,
                    label: Text('Relay'),
                    icon: Icon(Icons.lock_outline, size: 16),
                  ),
                ],
                selected: <_DaemonConnectionMode>{_mode},
                onSelectionChanged: (Set<_DaemonConnectionMode> selection) {
                  setState(() => _mode = selection.first);
                },
              ),
              const SizedBox(height: 14),
              TextFormField(
                key: const Key('add-daemon-name'),
                controller: _name,
                autofocus: widget.initialRelay == null,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(labelText: 'Name'),
              ),
              const SizedBox(height: 12),
              TextFormField(
                key: const Key('add-daemon-url'),
                controller: _url,
                textInputAction: TextInputAction.next,
                onChanged: _handleAddressChanged,
                decoration: InputDecoration(
                  labelText: isRelay
                      ? 'Relay ID or pairing URI'
                      : 'Host or URL',
                  hintText: isRelay
                      ? 'sd1_… or speeddial://relay?…'
                      : 'localhost:7331',
                  suffixIcon: isRelay
                      ? IconButton(
                          key: const Key('add-daemon-paste-relay'),
                          tooltip: 'Paste from clipboard',
                          icon: const Icon(Icons.content_paste, size: 18),
                          onPressed: _pasteRelayInput,
                        )
                      : null,
                ),
                validator: (String? value) {
                  final String trimmed = value?.trim() ?? '';
                  if (trimmed.isEmpty) {
                    return isRelay
                        ? 'Relay ID is required'
                        : 'Host or URL is required';
                  }
                  if (isRelay && RelayPairingLink.tryParse(trimmed) == null) {
                    return 'Enter a valid sd1_… relay ID or speeddial://relay URI';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 12),
              TextFormField(
                key: const Key('add-daemon-token'),
                controller: _token,
                obscureText: true,
                onFieldSubmitted: (String _) => _submit(),
                decoration: const InputDecoration(
                  labelText: 'Token (optional)',
                ),
              ),
              if (isRelay) ...<Widget>[
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Icon(
                        Icons.verified_user_outlined,
                        size: 14,
                        color: scheme.primary,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'End-to-end encrypted via Noise protocol. Run '
                        '"speeddial serve --relay" on your host and paste its '
                        'Relay ID or scan its QR code.',
                        style: textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('add-daemon-submit'),
          onPressed: _submitting ? null : _submit,
          child: Text(editing ? 'Save' : 'Add'),
        ),
      ],
    );
  }
}

/// Buddies list for the currently selected daemon, rendered above Projects.
class _BuddiesSection extends StatefulWidget {
  const _BuddiesSection({this.onBuddySelected});

  final VoidCallback? onBuddySelected;

  @override
  State<_BuddiesSection> createState() => _BuddiesSectionState();
}

class _BuddiesSectionState extends State<_BuddiesSection> {
  final Set<String> _loadedDaemons = <String>{};

  void _ensureLoaded(AppData data, String daemonId) {
    if (data.connections.isDisabled(daemonId)) return;
    if (!_loadedDaemons.add(daemonId)) return;
    Future<void>.microtask(() {
      if (!mounted) return;
      data.buddies.refresh(daemonId).catchError((Object _) {});
    });
  }

  Future<void> _createBuddy(BuildContext context, String daemonId) async {
    final AppData data = AppScope.of(context);
    final Buddy? created = await Navigator.of(context).push<Buddy>(
      MaterialPageRoute<Buddy>(
        builder: (BuildContext _) =>
            AppScope(data: data, child: BuddyConfigPage(daemonId: daemonId)),
      ),
    );
    if (created != null && mounted) {
      data.selection.selectBuddy(daemonId: daemonId, buddyId: created.id);
      widget.onBuddySelected?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppData data = AppScope.of(context);
    final ColorScheme scheme = Theme.of(context).colorScheme;

    return ListenableBuilder(
      listenable: Listenable.merge(<Listenable>[
        data.selection,
        data.connections,
        data.buddies,
      ]),
      builder: (BuildContext context, Widget? _) {
        final String? daemonId = data.selection.selectedDaemonId;
        if (daemonId == null || data.connections.isDisabled(daemonId)) {
          return const SizedBox.shrink();
        }
        _ensureLoaded(data, daemonId);
        final List<Buddy> buddies = data.buddies.buddiesFor(daemonId);
        final bool dormant = data.connections.statusOf(daemonId).outOfReach;
        final String? selectedBuddyId = data.selection.selectedBuddyId;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 8, 4),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      'Buddies',
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  IconButton(
                    key: const Key('add-buddy'),
                    tooltip: 'New Buddy',
                    icon: const Icon(Icons.add, size: 18),
                    visualDensity: VisualDensity.compact,
                    onPressed: dormant
                        ? null
                        : () => _createBuddy(context, daemonId),
                  ),
                ],
              ),
            ),
            if (buddies.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: Text(
                  'No buddies yet',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              )
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 168),
                child: ListView.builder(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 6),
                  itemCount: buddies.length,
                  itemBuilder: (BuildContext context, int index) {
                    final Buddy buddy = buddies[index];
                    final bool selected = selectedBuddyId == buddy.id;
                    final bool hasError =
                        buddy.status == BuddyStatus.error && !dormant;
                    final String errorTooltip =
                        buddy.lastError?.trim().isNotEmpty == true
                        ? buddy.lastError!.trim()
                        : 'Last turn failed';
                    return Tooltip(
                      message: hasError ? errorTooltip : '',
                      child: Material(
                        color: selected
                            ? scheme.secondaryContainer.withValues(alpha: 0.65)
                            : Colors.transparent,
                        child: InkWell(
                          key: Key('buddy-row-${buddy.id}'),
                          onTap: () {
                            data.selection.selectBuddy(
                              daemonId: daemonId,
                              buddyId: buddy.id,
                            );
                            widget.onBuddySelected?.call();
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 8,
                            ),
                            child: Row(
                              children: <Widget>[
                                BuddyStatusGlyph(
                                  status: buddy.status,
                                  size: 18,
                                  dormant: dormant,
                                  color: parseBuddyColor(buddy.color),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    buddy.name,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodyMedium
                                        ?.copyWith(
                                          fontWeight: selected
                                              ? FontWeight.w600
                                              : FontWeight.normal,
                                        ),
                                  ),
                                ),
                                if (buddy.pendingWatcherApprovals > 0)
                                  Padding(
                                    padding: const EdgeInsets.only(left: 6),
                                    child: Tooltip(
                                      message:
                                          '${buddy.pendingWatcherApprovals} watcher(s) awaiting approval',
                                      child: Icon(
                                        Icons.shield_outlined,
                                        size: 14,
                                        color: scheme.tertiary,
                                      ),
                                    ),
                                  ),
                                if (buddy.unreadCount > 0)
                                  Container(
                                    margin: const EdgeInsets.only(left: 6),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: scheme.primary,
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: Text(
                                      '${buddy.unreadCount}',
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelSmall
                                          ?.copyWith(color: scheme.onPrimary),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        );
      },
    );
  }
}
