import 'package:flutter/material.dart';
import 'package:isar/isar.dart';
import 'dart:async';
import '../services/enhanced_sync_service.dart';
import '../services/base_inventory_sync_service.dart';
import '../services/base_transaction_sync_service.dart';
import '../services/sync_history_window.dart';
import '../widgets/sync_scope_dialog.dart';
import '../services/signalr_service.dart';
import '../services/auth_service.dart';
import '../services/inventory_service.dart';
import '../services/taxonomy_mode_service.dart';
import '../services/user_directory_service.dart';
import '../services/invoice_service.dart';
import '../services/inventory_image_service.dart';
import '../services/quotation_service.dart';
import '../services/offline_first_service.dart';
import '../services/printer_service.dart';
import '../widgets/printer_setup_sheet.dart';
import 'receipt_templates_page.dart';
import '../main.dart';
import '../sync_info.dart';
import '../company.dart';
import '../models/quote.dart';
import '../models/quote_item.dart';
import '../models/quotation.dart';
import '../models/invoice.dart';
import '../models/customer.dart';
import '../models/inventory_item.dart';
import '../models/in_stock_uom.dart';
import '../models/in_stock_plu.dart';
import '../models/in_stock_location.dart';
import '../models/sync_checkpoint.dart';
import '../models/group_lookup.dart';
import '../models/department_lookup.dart';
import '../models/plu.dart';
import '../models/customer_plu.dart';
import 'debug_logs_page.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({Key? key}) : super(key: key);

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> with SingleTickerProviderStateMixin {
  late final EnhancedSyncService _syncService;
  final SignalRService _signalRService = SignalRService();
  final AuthService _authService = AuthService();
  final InventoryImageService _imageService = InventoryImageService();
  late final AnimationController _animationController;
  late final Animation<double> _rotationAnimation;
  StreamSubscription<bool>? _syncStatusSubscription;
  Timer? _refreshTimer;
  
  bool _isSyncing = false;
  String _syncStatus = 'Ready';
  DateTime? _lastSyncTime;
  double _syncProgress = 0.0;
  
  // Cache statistics
  int _quotesCount = 0;
  int _quoteItemsCount = 0;
  int _unsyncedQuotesCount = 0;
  int _invoicesCount = 0;
  int _invoiceItemsCount = 0;
  int _customersCount = 0;
  int _inventoryCount = 0;
  int _pluCount = 0;
  int _customerPluCount = 0;
  int _groupsCount = 0;
  int _departmentsCount = 0;
  int _uomCount = 0;
  
  // Image cache statistics
  int _cachedImagesCount = 0;
  String _imageCacheSize = '0 MB';
  
  // Connection status
  bool _isOnline = false;
  bool _signalRConnected = false;

  // Taxonomy source toggle (per-device): PI_Group vs Web_Group
  TaxonomyMode _taxonomyMode = TaxonomyMode.pi;
  List<Quotation> _unsyncedQuotations = [];
  bool _showUnsyncedTable = false;
  
  @override
  void initState() {
    super.initState();
    _syncService = EnhancedSyncService(isar, _signalRService);
    _imageService.initialize();
    _loadPrinter();

    // Warm the taxonomy-mode cache and reflect in UI
    TaxonomyModeService.instance.getMode().then((m) {
      if (mounted) setState(() => _taxonomyMode = m);
    });
    
    // Setup animation controller for sync icon
    _animationController = AnimationController(
      duration: const Duration(seconds: 2),
      vsync: this,
    );
    _rotationAnimation = Tween<double>(
      begin: 0,
      end: 2 * 3.14159,
    ).animate(CurvedAnimation(
      parent: _animationController,
      curve: Curves.linear,
    ));
    
    // Listen to sync status
    _syncStatusSubscription = _syncService.syncStatus.listen((isSyncing) {
      setState(() {
        _isSyncing = isSyncing;
        if (isSyncing) {
          _animationController.repeat();
        } else {
          _animationController.stop();
          _loadCacheStats();
        }
      });
    });
    
    // Auto-refresh stats every 30 seconds
    _refreshTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!_isSyncing) _loadCacheStats();
    });
    
    _loadCacheStats();
    _loadLastSyncTime();
    _checkConnectionStatus();
  }
  
  @override
  void dispose() {
    _animationController.dispose();
    _syncStatusSubscription?.cancel();
    _refreshTimer?.cancel();
    super.dispose();
  }
  
  Future<void> _checkConnectionStatus() async {
    try {
      final isOnline = await OfflineFirstService.isServerReachable();
      setState(() {
        _isOnline = isOnline;
        _signalRConnected = _signalRService.isConnected;
      });
    } catch (e) {
      setState(() {
        _isOnline = false;
        _signalRConnected = false;
      });
    }
  }
  
  Future<void> _syncRolesAndAccess() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing roles and access mappings...';
    });

    try {
      await _syncService.syncRolesAndAccess();
      await _loadCacheStats();

      setState(() {
        _syncStatus = 'Roles and access sync completed';
      });

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('✅ Roles and access synced successfully'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      setState(() {
        _syncStatus = 'Roles sync failed: $e';
      });

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Roles sync failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
      });
    }
  }
  
  Future<void> _loadCacheStats() async {
    try {
      // Load all statistics in parallel for better performance
      final quotesCount = await isar.quotes.count();
      final quoteItemsCount = await isar.quoteItems.count();
      final unsyncedQuotesCount = await isar.quotations.filter().isSyncedEqualTo(false).count();
      final unsyncedQuotations = await isar.quotations.filter().isSyncedEqualTo(false).findAll();
      final invoicesCount = await isar.invoices.count();
      final invoiceItemsCount = await isar.invoiceItems.count();
      final customersCount = await isar.customers.count();
      final inventoryCount = await isar.inventoryItems.count();
      final pluCount = await isar.plus.count();
      final customerPluCount = await isar.customerPlus.count();
      final groupsCount = await isar.groupLookups.count();
      final departmentsCount = await isar.departmentLookups.count();
      final uomCount = await isar.inStockUoms.count();
      
      // Load image cache stats
      final imageStats = await _imageService.getCacheStats();
      
      print('📊 SETTINGS: Unsynced quotations count: $unsyncedQuotesCount');
      print('📊 SETTINGS: Unsynced quotations list length: ${unsyncedQuotations.length}');
      if (unsyncedQuotations.isNotEmpty) {
        print('📊 SETTINGS: First unsynced: ${unsyncedQuotations.first.quotePreLabel}');
      }
      
      setState(() {
        _quotesCount = quotesCount;
        _quoteItemsCount = quoteItemsCount;
        _unsyncedQuotesCount = unsyncedQuotesCount;
        _unsyncedQuotations = unsyncedQuotations;
        _invoicesCount = invoicesCount;
        _invoiceItemsCount = invoiceItemsCount;
        _customersCount = customersCount;
        _inventoryCount = inventoryCount;
        _pluCount = pluCount;
        _customerPluCount = customerPluCount;
        _groupsCount = groupsCount;
        _departmentsCount = departmentsCount;
        _uomCount = uomCount;
        
        _cachedImagesCount = imageStats['totalCachedImages'] ?? 0;
        _imageCacheSize = imageStats['totalSizeFormatted'] ?? '0 MB';
      });
    } catch (e) {
      print('Error loading cache stats: $e');
    }
  }
  
  Future<void> _loadLastSyncTime() async {
    try {
      final syncInfo = await isar.syncInfos.where().idEqualTo(SyncInfo.singletonId).findFirst();
      setState(() {
        _lastSyncTime = syncInfo?.lastSyncTime;
      });
    } catch (e) {
      print('Error loading last sync time: $e');
    }
  }
  
  Future<void> _performFullSync() async {
    if (!mounted) return;

    // Ask how far back to pull the ledger BEFORE starting. This is the one
    // decision that determines whether the sync takes one minute or twenty,
    // and it is only answerable by whoever is holding the device.
    final choice = await SyncScopeDialog.show(context);
    if (choice == null || !mounted) return; // dismissed

    // Widening the window needs the ledger watermarks cleared, or the newly
    // included older documents are never requested and the setting appears to
    // do nothing. Must happen BEFORE the window is stored, since the
    // comparison is against the previous value.
    final widened = await SyncHistoryWindow.isWiderThanStored(choice.days);
    await SyncHistoryWindow.setDays(choice.days);

    if (widened) {
      final selectedCompany = await _authService.getSelectedCompany();
      final raw = selectedCompany?['companyCode'] ?? 1;
      final companyCode = raw is String ? (int.tryParse(raw) ?? 1) : raw as int;
      await BaseTransactionSyncService().resetLedgerCheckpoints(companyCode);
    }

    if (!mounted) return;
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => _FullSyncProgressDialog(syncService: _syncService),
    ).then((_) async {
      // Reload stats after sync completes
      await _loadCacheStats();
      await _loadLastSyncTime();
    });
  }
  
  Future<void> _syncUomPricing() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing UOM pricing data...';
    });
    
    try {
      final inventoryService = InventoryService();
      
      // Get all inventory items to sync their UOM pricing
      final inventoryItems = await isar.inventoryItems.where().findAll();
      int syncedCount = 0;
      int totalItems = inventoryItems.length;
      
      for (final item in inventoryItems) {
        setState(() {
          _syncStatus = 'Syncing UOM pricing... ($syncedCount/$totalItems)';
        });
        
        try {
          // Force refresh to get latest UOM pricing from server
          await inventoryService.getUomPricing(
            companyCode: item.companyCode,
            skuNo: item.skuNo,
            forceRefresh: true,
          );
          syncedCount++;
        } catch (e) {
          print('⚠️ Failed to sync UOM pricing for SKU ${item.skuNo}: $e');
          // Continue with next item
        }
        
        // Small delay to prevent overwhelming the server
        if (syncedCount % 10 == 0) {
          await Future.delayed(const Duration(milliseconds: 100));
        }
      }
      
      await _loadCacheStats(); // Refresh stats
      
      setState(() {
        _syncStatus = 'UOM pricing sync completed! Synced $syncedCount items';
      });
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✅ Synced UOM pricing for $syncedCount items'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      setState(() {
        _syncStatus = 'UOM pricing sync failed: $e';
      });
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ UOM pricing sync failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
      });
    }
  }
  
  /// Pull the PI_Users directory so the "Assigned To" picker works offline.
  Future<void> _syncUsers() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing users…';
    });
    try {
      final n = await UserDirectoryService().sync();
      setState(() => _syncStatus =
          n > 0 ? 'Synced $n users' : 'No users returned — check connection');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            backgroundColor: n > 0 ? Colors.green : Colors.orange,
            content: Text(n > 0
                ? '✅ Synced $n users'
                : '⚠️ Could not sync users — offline?'),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(backgroundColor: Colors.red, content: Text('User sync failed: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isSyncing = false);
    }
  }

  Future<void> _syncGroupsAndDepartments() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing group & department descriptions...';
    });
    
    try {
      final inventoryService = InventoryService();
      
      // Get all companies using collection accessor
      final IsarCollection<Company> companyCollection = isar.collection<Company>();
      final companies = await companyCollection.where().findAll();
      int totalGroups = 0;
      int totalDepartments = 0;
      
      for (final company in companies) {
        final companyCode = int.tryParse(company.companyCode ?? '0') ?? 0;
        if (companyCode <= 0) continue;
        
        setState(() {
          _syncStatus = 'Syncing lookups for ${company.companyName}...';
        });
        
        // Fetch and cache BOTH taxonomies (pi + web) for offline use.
        for (final mode in TaxonomyMode.values) {
          final groups =
              await inventoryService.getGroupMap(companyCode: companyCode, mode: mode);
          totalGroups += groups.length;

          final departments =
              await inventoryService.getDepartmentMap(companyCode: companyCode, mode: mode);
          totalDepartments += departments.length;
        }
      }
      
      setState(() {
        _syncStatus = 'Sync completed! $totalGroups groups, $totalDepartments departments';
      });
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✅ Synced $totalGroups groups, $totalDepartments departments'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      setState(() {
        _syncStatus = 'Sync failed: $e';
      });
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Sync failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
      });
    }
  }
  
  Future<void> _clearCache(String type) async {
    // Quotations that have never reached the server are kept, not cleared.
    // Say so up front: "sync is stuck, clear the cache" is exactly the reflex
    // that used to destroy them.
    final unsentCount = (type == 'Quotations' || type == 'All')
        ? await isar.quotations.filter().isSyncedEqualTo(false).count()
        : 0;
    final keepNote = unsentCount > 0
        ? '\n\n$unsentCount unsent quotation${unsentCount == 1 ? '' : 's'} '
            'and the matching items will be kept.'
        : '';

    // The count above is an await, so the widget may be gone by now.
    if (!mounted) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear Cache'),
        content: Text('Are you sure you want to clear $type cache?\n\n'
            'This will remove all locally stored data and require a fresh '
            'sync.$keepNote'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    
    if (confirmed != true) return;
    
    int preservedQuotations = 0;

    try {
      await isar.writeTxn(() async {
        switch (type) {
          case 'Quotations':
            await isar.collection<Quote>().clear();
            preservedQuotations = await _clearQuoteItemsKeepingUnsynced();
            // Drop the per-(company,table) checkpoints for quote tables so
            // the next BaseTxnSync starts fresh instead of trying delta-only.
            await isar.syncCheckpoints
                .filter()
                .tableNameEqualTo('MP_Quote')
                .or()
                .tableNameEqualTo('MP_Quote_Item')
                .deleteAll();
            break;
          case 'Invoices':
            await isar.collection<Invoice>().clear();
            await isar.collection<InvoiceItem>().clear();
            // Drop the per-(company,table) checkpoints for invoice tables so
            // the next BaseTxnSync starts fresh instead of trying delta-only.
            await isar.syncCheckpoints
                .filter()
                .tableNameEqualTo('mp_invoice')
                .or()
                .tableNameEqualTo('mp_invoice_item')
                .deleteAll();
            break;
          case 'Customers':
            await isar.collection<Customer>().clear();
            break;
          case 'Inventory':
            await isar.collection<InventoryItem>().clear();
            await isar.collection<InStockUom>().clear();
            await isar.collection<InStockPlu>().clear();
            await isar.collection<InStockLocation>().clear();
            await isar.collection<CustomerPlu>().clear();
            await isar.collection<SyncCheckpoint>().clear();
            break;
          case 'All':
            await isar.collection<Quote>().clear();
            preservedQuotations = await _clearQuoteItemsKeepingUnsynced();
            await isar.collection<Invoice>().clear();
            await isar.collection<InvoiceItem>().clear();
            await isar.collection<Customer>().clear();
            await isar.collection<InventoryItem>().clear();
            await isar.collection<InStockUom>().clear();
            await isar.collection<InStockPlu>().clear();
            await isar.collection<InStockLocation>().clear();
            await isar.collection<CustomerPlu>().clear();
            await isar.collection<SyncCheckpoint>().clear();
            break;
        }
      });
      
      await _loadCacheStats();
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(preservedQuotations > 0
                ? '✅ $type cache cleared — kept $preservedQuotations unsent '
                    'quotation${preservedQuotations == 1 ? '' : 's'}'
                : '✅ $type cache cleared'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Failed to clear cache: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }
  
  /// Clear the cached quote lines, except those belonging to a quotation that
  /// has not reached the server yet.
  ///
  /// Those lines are the only copy of the document. Dropping them strands the
  /// header permanently: the uploader refuses to send a header with no items
  /// (`if (quotationItems.isEmpty)` in QuotationService), so the quotation can
  /// never sync, and nothing in the UI says why. It reports "Uploaded 0 of 1"
  /// and the row sits there forever.
  ///
  /// This is how FS36/SQ/2611005, FS34/SQ/2611046-2611050 and FS44/SQ/2611001
  /// were lost. The first six were recovered only because the backup log is
  /// written before the database save, never from the database itself.
  ///
  /// Must be called inside a write transaction.
  Future<int> _clearQuoteItemsKeepingUnsynced() async {
    final pending =
        await isar.quotations.filter().isSyncedEqualTo(false).findAll();

    if (pending.isEmpty) {
      await isar.collection<QuoteItem>().clear();
      return 0;
    }

    final keep = <String>{
      for (final q in pending) '${q.companyCode}|${q.quotePreLabel}',
    };

    // Delete by id rather than clear(): a whole-collection clear is what loses
    // the documents, and there is no Isar filter for "not in this set".
    final doomed = (await isar.quoteItems.where().findAll())
        .where((i) => !keep.contains('${i.companyCode}|${i.quotePreLabel}'))
        .map((i) => i.id)
        .toList();

    await isar.quoteItems.deleteAll(doomed);
    return pending.length;
  }

  String _formatLastSync() {
    if (_lastSyncTime == null) return 'Never';
    
    final now = DateTime.now();
    final diff = now.difference(_lastSyncTime!);
    
    if (diff.inMinutes < 1) return 'Just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    return '${diff.inDays}d ago';
  }
  
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.grey.shade100,
      body: SafeArea(
        child: Column(
          children: [
            // Compact Header
            _buildCompactHeader(),
            
            // Main Content
            Expanded(
              child: RefreshIndicator(
                onRefresh: () async {
                  await _checkConnectionStatus();
                  await _loadCacheStats();
                  await _loadLastSyncTime();
                },
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Connection Status Card
                      _buildConnectionStatus(),
                      
                      // Sync Progress (if syncing)
                      if (_isSyncing) ...[
                        const SizedBox(height: 8),
                        _buildSyncProgress(),
                      ],
                      
                      const SizedBox(height: 16),
                      
                      // Preferences
                      _buildSectionTitle('Preferences'),
                      const SizedBox(height: 8),
                      _buildTaxonomyModeToggle(),

                      const SizedBox(height: 16),

                      // Quick Actions
                      _buildSectionTitle('Quick Actions'),
                      const SizedBox(height: 8),
                      _buildActionButtons(),
                      
                      const SizedBox(height: 16),
                      
                      // Storage Overview
                      _buildSectionTitle('Storage Overview'),
                      const SizedBox(height: 8),
                      _buildStorageOverview(),
                      
                      const SizedBox(height: 16),
                      
                      // Detailed Statistics
                      _buildSectionTitle('Detailed Statistics'),
                      const SizedBox(height: 8),
                      _buildDetailedStats(),
                      
                      const SizedBox(height: 16),
                      
                      // Maintenance
                      _buildSectionTitle('Maintenance'),
                      const SizedBox(height: 8),
                      _buildMaintenanceSection(),
                      
                      const SizedBox(height: 24),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompactHeader() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.05),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        children: [
          GestureDetector(
            onTap: () => Navigator.pop(context),
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.grey.shade100,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Icon(Icons.arrow_back, size: 20),
            ),
          ),
          const SizedBox(width: 12),
          const Expanded(
            child: Text(
              'Sync & Storage',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
          ),
          // Online status badge
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: _isOnline ? Colors.green.shade50 : Colors.orange.shade50,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    color: _isOnline ? Colors.green : Colors.orange,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  _isOnline ? 'Online' : 'Offline',
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w500,
                    color: _isOnline ? Colors.green.shade700 : Colors.orange.shade700,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          // Refresh button
          GestureDetector(
            onTap: _isSyncing ? null : () async {
              await _checkConnectionStatus();
              await _loadCacheStats();
            },
            child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.blue.shade50,
                borderRadius: BorderRadius.circular(8),
              ),
              child: AnimatedBuilder(
                animation: _rotationAnimation,
                builder: (context, child) {
                  return Transform.rotate(
                    angle: _isSyncing ? _rotationAnimation.value : 0,
                    child: Icon(Icons.refresh, size: 18, color: Colors.blue.shade600),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
  
  Widget _buildConnectionStatus() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.04),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: _isOnline ? Colors.green.shade50 : Colors.grey.shade100,
              borderRadius: BorderRadius.circular(12),
            ),
            child: Icon(
              _isOnline ? Icons.cloud_done : Icons.cloud_off,
              size: 24,
              color: _isOnline ? Colors.green.shade600 : Colors.grey.shade600,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _isOnline ? 'Connected' : 'Offline Mode',
                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
                Text(
                  'Last sync: ${_formatLastSync()}',
                  style: TextStyle(fontSize: 11, color: Colors.grey.shade600),
                ),
              ],
            ),
          ),
          if (_signalRConnected)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: Colors.green.shade50,
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: const BoxDecoration(color: Colors.green, shape: BoxShape.circle),
                  ),
                  const SizedBox(width: 4),
                  Text('SignalR', style: TextStyle(fontSize: 10, color: Colors.green.shade700)),
                ],
              ),
            ),
        ],
      ),
    );
  }
  
  Widget _buildSyncProgress() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.blue.shade50,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: _syncProgress > 0 ? _syncProgress : null,
              minHeight: 4,
              backgroundColor: Colors.blue.shade100,
              valueColor: AlwaysStoppedAnimation<Color>(Colors.blue.shade600),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            _syncStatus,
            style: TextStyle(fontSize: 12, color: Colors.blue.shade700),
          ),
        ],
      ),
    );
  }
  
  /// Small label to break up the long Advanced Sync list into logical groups.
  Widget _buildSubSectionHeader(String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Row(
        children: [
          Text(
            title.toUpperCase(),
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: Colors.grey.shade600,
              letterSpacing: 0.6,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Container(height: 1, color: Colors.grey.shade300),
          ),
        ],
      ),
    );
  }

  Widget _buildTaxonomyModeToggle() {
    final isWeb = _taxonomyMode == TaxonomyMode.web;
    return Card(
      elevation: 1,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
      child: SwitchListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        title: const Text('Use Web taxonomy', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
        subtitle: Text(
          isWeb
              ? 'Filters use Web_Group / Web_Dept / Web_Category / Web_Sub_Dept'
              : 'Filters use PI_Group and In_Stock Dept / Category / SubDept',
          style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
        ),
        value: isWeb,
        onChanged: (v) async {
          final mode = v ? TaxonomyMode.web : TaxonomyMode.pi;
          await TaxonomyModeService.instance.setMode(mode);
          // Labels are cached per mode, but lazily — a device that has already
          // read PI keeps showing PI names until something evicts them, which
          // makes the switch look like it did nothing.
          InventoryService().clearTaxonomyCaches();
          // Option lists are mode-independent, but their labels are not.
          InventoryService().invalidateFilterOptions();
          if (!mounted) return;
          setState(() => _taxonomyMode = mode);
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            duration: const Duration(seconds: 3),
            content: Text(v
                ? 'Taxonomy: Web — groups, departments and their names now come '
                    'from Web_Group / Web_Dept'
                : 'Taxonomy: PI — groups, departments and their names now come '
                    'from PI_Group / PI_Department'),
          ));
        },
      ),
    );
  }

  Widget _buildSectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Text(
        title,
        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Colors.grey.shade700),
      ),
    );
  }
  
  Widget _buildActionButtons() {
    return Column(
      children: [
        // Primary Full Sync Button
        _buildActionButton(
          icon: Icons.sync_alt,
          label: 'Full Sync',
          subtitle: 'Sync all data: companies, customers, inventory, PLU, invoices',
          color: Colors.blue,
          onPressed: _isSyncing ? null : _performFullSync,
        ),
        
        const SizedBox(height: 16),
        
        // Advanced Sync Options (Expandable)
        Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            tilePadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            backgroundColor: Colors.grey.shade50,
            collapsedBackgroundColor: Colors.grey.shade50,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: Colors.grey.shade300),
            ),
            collapsedShape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
              side: BorderSide(color: Colors.grey.shade300),
            ),
            leading: Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: Colors.grey.shade200,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(Icons.tune, color: Colors.grey.shade700),
            ),
            title: const Text(
              'Advanced Sync Options',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
              ),
            ),
            subtitle: Text(
              'Individual sync operations',
              style: TextStyle(
                fontSize: 13,
                color: Colors.grey.shade600,
              ),
            ),
            children: [
              const Divider(height: 1),
              // Recommended (new base-table architecture)
              _buildSubSectionHeader('Recommended'),
              _buildCompactActionButton(
                icon: Icons.science_outlined,
                label: 'Sync Inventory (Base Tables)',
                color: Colors.teal,
                onPressed: _isSyncing ? null : _syncInventoryBaseTables,
              ),
              _buildCompactActionButton(
                icon: Icons.receipt_long_outlined,
                label: 'Sync Transactions (Invoices + Quotes)',
                color: Colors.blueGrey,
                onPressed: _isSyncing ? null : _syncInvoicesBaseTables,
              ),
              _buildCompactActionButton(
                icon: Icons.image,
                label: 'Sync Product Images',
                color: Colors.purple,
                onPressed: _isSyncing ? null : _syncImages,
              ),
              _buildCompactActionButton(
                icon: Icons.admin_panel_settings,
                label: 'Sync Roles & Access',
                color: Colors.deepPurple,
                onPressed: _isSyncing ? null : _syncRolesAndAccess,
              ),

              // Legacy / per-table (kept as fallback)
              _buildSubSectionHeader('Legacy (per table)'),
              _buildCompactActionButton(
                icon: Icons.description,
                label: 'Sync Quotations',
                color: Colors.blue,
                onPressed: _isSyncing ? null : _syncQuotations,
              ),
              _buildCompactActionButton(
                icon: Icons.list_alt,
                label: 'Sync Quotation Items',
                color: Colors.lightBlue,
                onPressed: _isSyncing ? null : _syncQuotationItems,
              ),
              _buildCompactActionButton(
                icon: Icons.receipt,
                label: 'Sync Invoices',
                color: Colors.green,
                onPressed: _isSyncing ? null : _syncInvoices,
              ),
              _buildCompactActionButton(
                icon: Icons.receipt_long,
                label: 'Sync Invoice Items',
                color: Colors.teal,
                onPressed: _isSyncing ? null : _syncInvoiceItems,
              ),
              _buildCompactActionButton(
                icon: Icons.qr_code_2,
                label: 'Sync PLU',
                color: Colors.orange,
                onPressed: _isSyncing ? null : _syncPLU,
              ),
              _buildCompactActionButton(
                icon: Icons.straighten,
                label: 'Sync UOM Pricing',
                color: Colors.cyan,
                onPressed: _isSyncing ? null : _syncUomPricing,
              ),
              _buildCompactActionButton(
                icon: Icons.person_pin,
                label: 'Sync Customer PLU',
                color: Colors.indigo,
                onPressed: _isSyncing ? null : _syncCustomerPLU,
              ),
              _buildCompactActionButton(
                icon: Icons.qr_code_scanner,
                label: 'Sync Barcode PLU (In_Stock_PLU)',
                color: Colors.deepOrange,
                onPressed: _isSyncing ? null : _syncInStockPLU,
              ),
            ],
          ),
        ),
      ],
    );
  }
  
  Widget _buildActionButton({
    required IconData icon,
    required String label,
    required String subtitle,
    required Color color,
    VoidCallback? onPressed,
  }) {
    return Material(
      elevation: 2,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        onTap: onPressed,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            gradient: onPressed == null
                ? null
                : LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      color.withOpacity(0.05),
                      color.withOpacity(0.1),
                    ],
                  ),
          ),
          child: Row(
            children: [
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: color.withOpacity(0.15),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: color),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 13,
                        color: Colors.grey.shade600,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                Icons.arrow_forward_ios,
                size: 16,
                color: Colors.grey.shade400,
              ),
            ],
          ),
        ),
      ),
    );
  }
  
  Widget _buildCompactActionButton({
    required IconData icon,
    required String label,
    required Color color,
    VoidCallback? onPressed,
  }) {
    return InkWell(
      onTap: onPressed,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(color: Colors.grey.shade200, width: 1),
          ),
        ),
        child: Row(
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: color.withOpacity(0.1),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(icon, color: color, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                  color: onPressed == null ? Colors.grey.shade400 : Colors.black87,
                ),
              ),
            ),
            Icon(
              Icons.chevron_right,
              size: 20,
              color: Colors.grey.shade400,
            ),
          ],
        ),
      ),
    );
  }
  
  Widget _buildStorageOverview() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Colors.blue.shade50,
            Colors.purple.shade50,
          ],
        ),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: Colors.blue.shade100,
          width: 1,
        ),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              _buildStorageStat(
                'Images',
                _cachedImagesCount.toString(),
                _imageCacheSize,
                Icons.image,
                Colors.purple,
              ),
              _buildStorageStat(
                'Invoices',
                _invoicesCount.toString(),
                '${_invoiceItemsCount} items',
                Icons.receipt_long,
                Colors.green,
              ),
              _buildStorageStat(
                'Inventory',
                _inventoryCount.toString(),
                '${_pluCount} PLUs',
                Icons.inventory_2,
                Colors.orange,
              ),
            ],
          ),
        ],
      ),
    );
  }
  
  Widget _buildStorageStat(
    String label,
    String value,
    String subtitle,
    IconData icon,
    Color color,
  ) {
    return Column(
      children: [
        Container(
          width: 56,
          height: 56,
          decoration: BoxDecoration(
            color: color.withOpacity(0.1),
            shape: BoxShape.circle,
          ),
          child: Icon(icon, color: color, size: 28),
        ),
        const SizedBox(height: 8),
        Text(
          value,
          style: const TextStyle(
            fontSize: 20,
            fontWeight: FontWeight.bold,
          ),
        ),
        Text(
          label,
          style: TextStyle(
            fontSize: 13,
            color: Colors.grey.shade700,
            fontWeight: FontWeight.w500,
          ),
        ),
        Text(
          subtitle,
          style: TextStyle(
            fontSize: 11,
            color: Colors.grey.shade600,
          ),
        ),
      ],
    );
  }
  
  Widget _buildDetailedStats() {
    return Column(
      children: [
        _buildStatCard('Quotations', _quotesCount, _quoteItemsCount, 'items', Icons.description, Colors.blue),
        const SizedBox(height: 8),
        _buildStatCard('Invoices', _invoicesCount, _invoiceItemsCount, 'items', Icons.receipt_long, Colors.green),
        const SizedBox(height: 8),
        _buildStatCard('Customers', _customersCount, _customerPluCount, 'PLU mappings', Icons.people, Colors.orange),
        const SizedBox(height: 8),
        _buildStatCard('PLU Codes', _pluCount, 0, '', Icons.qr_code_2, Colors.amber),
        const SizedBox(height: 8),
        _buildStatCard('Inventory', _inventoryCount, _uomCount, 'UOM options', Icons.inventory_2, Colors.purple),
        const SizedBox(height: 8),
        _buildStatCard('Lookups', _groupsCount, _departmentsCount, 'departments', Icons.category, Colors.teal),
      ],
    );
  }
  
  Widget _buildStatCard(
    String title,
    int mainCount,
    int subCount,
    String subLabel,
    IconData icon,
    Color color,
  ) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        boxShadow: [
          BoxShadow(
            color: Colors.grey.shade200,
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: ListTile(
        leading: Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: color.withOpacity(0.1),
            borderRadius: BorderRadius.circular(10),
          ),
          child: Icon(icon, color: color, size: 24),
        ),
        title: Text(
          title,
          style: const TextStyle(
            fontWeight: FontWeight.w600,
          ),
        ),
        subtitle: Text(
          '$subCount $subLabel',
          style: TextStyle(
            fontSize: 12,
            color: Colors.grey.shade600,
          ),
        ),
        trailing: Text(
          mainCount.toString(),
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.bold,
            color: color,
          ),
        ),
      ),
    );
  }
  
  /// Subtitle for the printer button — the configured printer, or a prompt.
  String _printerLabel = 'Not set up';

  Future<void> _loadPrinter() async {
    final s = await PrinterService().settings(refresh: true);
    if (!mounted) return;
    setState(() {
      _printerLabel = s.isConfigured
          ? '${s.displayName} · ${s.paperWidthMm}mm'
          : 'Not set up — tap to pair a Bluetooth or network printer';
    });
  }

  Widget _buildMaintenanceSection() {
    return Column(
      children: [
        _buildMaintenanceButton(
          'Receipt Printer',
          _printerLabel,
          Icons.print_outlined,
          Colors.deepPurple,
          () async {
            await PrinterSetupSheet.show(context);
            await _loadPrinter();
          },
        ),
        const SizedBox(height: 12),
        _buildMaintenanceButton(
          'Receipt Templates',
          'Layouts, grouping and header/footer text for pick & pack',
          Icons.receipt_long_outlined,
          Colors.deepPurple,
          () => Navigator.push(
            context,
            MaterialPageRoute(builder: (_) => const ReceiptTemplatesPage()),
          ),
        ),
        const SizedBox(height: 12),
        _buildMaintenanceButton(
          'Debug Logs',
          'View logs and recovery tools',
          Icons.bug_report,
          Colors.brown,
          () => Navigator.push(
            context,
            MaterialPageRoute(builder: (context) => const DebugLogsPage()),
          ),
        ),
        const SizedBox(height: 12),
        _buildMaintenanceButton(
          'Clear All Cache',
          'Remove all cached data',
          Icons.delete_sweep,
          Colors.red,
          () => _clearCache('All'),
        ),
        const SizedBox(height: 12),
        _buildMaintenanceButton(
          'Clear Image Cache',
          'Free up $_imageCacheSize',
          Icons.image_not_supported,
          Colors.orange,
          _clearImageCache,
        ),
        const SizedBox(height: 12),
        _buildMaintenanceButton(
          'Sync Users',
          'Refresh the Assigned To directory (PI_Users)',
          Icons.people_alt_outlined,
          Colors.indigo,
          () { if (!_isSyncing) _syncUsers(); },
        ),
        const SizedBox(height: 12),
        _buildMaintenanceButton(
          'Sync Groups & Departments',
          'Refresh filter descriptions (both taxonomies)',
          Icons.category_outlined,
          Colors.teal,
          () { if (!_isSyncing) _syncGroupsAndDepartments(); },
        ),
      ],
    );
  }
  
  Widget _buildMaintenanceButton(
    String label,
    String subtitle,
    IconData icon,
    Color color,
    VoidCallback onPressed,
  ) {
    return OutlinedButton(
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        padding: const EdgeInsets.all(16),
        side: BorderSide(color: color.withOpacity(0.5)),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
        ),
      ),
      child: Row(
        children: [
          Icon(icon, color: color),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    color: color,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  subtitle,
                  style: TextStyle(
                    fontSize: 12,
                    color: Colors.grey.shade600,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
  
  Future<void> _showQuotationSyncDebug() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Loading debug info...';
    });
    
    try {
      final quotationService = QuotationService(signalRService);
      final debugInfo = await quotationService.getSyncDebugInfo();
      
      if (mounted) {
        showDialog(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Quotation Sync Debug'),
            content: SizedBox(
              width: double.maxFinite,
              height: 400,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Unsynced Quotations: ${debugInfo['totalUnsynced']}',
                      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
                    ),
                    const Divider(),
                    ...((debugInfo['quotations'] as List).map((q) {
                      final status = q['status'] as String;
                      final color = status == 'OK' ? Colors.green : Colors.red;
                      
                      return Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Icon(
                                    status == 'OK' ? Icons.check_circle : Icons.error,
                                    color: color,
                                    size: 20,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      q['quoteLabel'],
                                      style: const TextStyle(fontWeight: FontWeight.bold),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 8),
                              Text('Company: ${q['companyCode']}'),
                              Text('Customer: ${q['customer']}'),
                              Text('Items Found: ${q['itemsFound']}', 
                                style: TextStyle(
                                  color: q['itemsFound'] == 0 ? Colors.red : Colors.green,
                                  fontWeight: FontWeight.bold,
                                )),
                              Text('Total Items in DB: ${q['totalItemsInDb']}'),
                              Text('Company Items: ${q['companyItemsCount']}'),
                            ],
                          ),
                        ),
                      );
                    }).toList()),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Close'),
              ),
            ],
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Debug failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
        _syncStatus = '';
      });
    }
  }

  Future<void> _uploadQuotations() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Uploading pending quotations...';
    });
    
    try {
      final quotationService = QuotationService(signalRService);
      final results = await quotationService.syncUnsyncedQuotationsWithDetails();
      await _loadCacheStats();
      
      setState(() {
        _syncStatus = 'Upload completed';
      });
      
      if (mounted) {
        // Show detailed results dialog
        showDialog(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('Quotation Sync Results'),
            content: SizedBox(
              width: double.maxFinite,
              height: 400,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Total: ${results['total']}', style: TextStyle(fontWeight: FontWeight.bold)),
                    Text('✅ Synced: ${results['synced']}', style: TextStyle(color: Colors.green)),
                    Text('⚠️ Skipped: ${results['skipped']}', style: TextStyle(color: Colors.orange)),
                    Text('❌ Failed: ${results['failed']}', style: TextStyle(color: Colors.red)),
                    Divider(),
                    ...((results['details'] as List).map((detail) {
                      final status = detail['status'] as String;
                      Color color = Colors.grey;
                      IconData icon = Icons.info;
                      
                      if (status == 'SUCCESS') {
                        color = Colors.green;
                        icon = Icons.check_circle;
                      } else if (status == 'SKIPPED') {
                        color = Colors.orange;
                        icon = Icons.warning;
                      } else if (status == 'FAILED') {
                        color = Colors.red;
                        icon = Icons.error;
                      }
                      
                      return Card(
                        margin: EdgeInsets.only(bottom: 8),
                        child: ListTile(
                          leading: Icon(icon, color: color),
                          title: Text(detail['quote']),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('Status: $status'),
                              if (detail['reason'] != null) 
                                Text('Reason: ${detail['reason']}', style: TextStyle(color: Colors.red)),
                              if (detail['totalItemsInDb'] != null)
                                Text('Total items in DB: ${detail['totalItemsInDb']}'),
                              if (detail['itemsSynced'] != null)
                                Text('Items synced: ${detail['itemsSynced']}'),
                              if (detail['itemDebug'] != null)
                                Text('${detail['itemDebug']}', style: TextStyle(fontSize: 11, color: Colors.blue)),
                              if (detail['error'] != null)
                                Text('Error: ${detail['error']}', style: TextStyle(color: Colors.red, fontSize: 11)),
                            ],
                          ),
                        ),
                      );
                    }).toList()),
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text('Close'),
              ),
            ],
          ),
        );
      }
    } catch (e) {
      setState(() {
        _syncStatus = 'Upload failed: $e';
      });
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Upload failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
      });
    }
  }

  Future<void> _syncImages() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Downloading product images...';
    });
    
    try {
      // Initialize image service
      final imageService = InventoryImageService();
      await imageService.initialize();
      
      // Get all companies
      final companies = await isar.companys.where().findAll();
      int totalImagesDownloaded = 0;
      
      for (final company in companies) {
        final companyCode = int.tryParse(company.companyCode ?? '0') ?? 0;
        if (companyCode <= 0) continue;
        
        // Check if this company has image configuration
        if (!imageService.hasImageConfig(companyCode)) {
          continue;
        }
        
        setState(() {
          _syncStatus = 'Downloading images for ${company.companyName}...';
        });
        
        // Get all inventory items for this company
        final inventoryItems = await isar.inventoryItems
            .filter()
            .companyCodeEqualTo(companyCode)
            .findAll();
        
        // Download images in batches using smart UOM detection
        final List<Future<String?>> downloadTasks = [];
        int processedCount = 0;
        int successCount = 0;
        
        for (final item in inventoryItems) {
          // Check if already cached (check for any cached image for this SKU)
          final cachedImage = await imageService.findAnyCachedImageForSku(companyCode, item.skuNo);
          if (cachedImage == null) {
            // Queue download with smart UOM detection
            downloadTasks.add(
              imageService.downloadImageWithSmartUom(companyCode, item.skuNo)
                .timeout(const Duration(seconds: 30), onTimeout: () {
                  print('⏱️ Timeout downloading SKU ${item.skuNo}');
                  return null;
                })
            );
            
            // Process in batches of 10 (reduced from 20 for better stability)
            if (downloadTasks.length >= 10) {
              final results = await Future.wait(downloadTasks);
              final successful = results.where((path) => path != null).length;
              processedCount += downloadTasks.length;
              successCount += successful;
              totalImagesDownloaded += successful;
              downloadTasks.clear();
              
              setState(() {
                _syncStatus = '${company.companyName}: $successCount successful, $processedCount processed';
              });
              
              print('📊 Batch complete: $successful/$processedCount successful');
            }
          }
        }
        
        // Process remaining downloads
        if (downloadTasks.isNotEmpty) {
          final results = await Future.wait(downloadTasks);
          final successful = results.where((path) => path != null).length;
          successCount += successful;
          totalImagesDownloaded += successful;
          
          print('📊 Final batch: $successful/${downloadTasks.length} successful');
          print('📊 Total for ${company.companyName}: $successCount successful downloads');
        }
      }
      
      await _loadCacheStats();
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✅ Downloaded $totalImagesDownloaded new images'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      print('❌ Image sync error: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Image sync failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
        _syncStatus = 'Ready';
      });
    }
  }
  
  Future<void> _syncInvoices() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing invoices...';
    });
    
    try {
      final invoiceService = InvoiceService(_signalRService);
      final customers = await isar.customers.where().findAll();
      int totalSynced = 0;
      
      for (final customer in customers) {
        if (customer.code.isEmpty || customer.companyCode == null) continue;
        
        setState(() {
          _syncStatus = 'Syncing invoices for ${customer.name}...';
        });
        
        final invoices = await invoiceService.getInvoices(
          companyCode: customer.companyCode,
          customerCode: customer.code,
        );
        
        totalSynced += invoices.length as int;
      }
      
      await _loadCacheStats();
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✅ Synced $totalSynced invoices'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Invoice sync failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
        _syncStatus = 'Ready';
      });
    }
  }
  
  Future<void> _syncInvoiceItems() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing invoice items...';
    });
    
    try {
      final invoiceService = InvoiceService(_signalRService);
      final invoices = await isar.invoices.where().findAll();
      int totalSynced = 0;
      int processedCount = 0;
      
      for (final invoice in invoices) {
        if (invoice.invoicePreLabel.isEmpty || invoice.companyCode == null) continue;
        
        processedCount++;
        setState(() {
          _syncStatus = 'Syncing items for invoice ${processedCount}/${invoices.length}...';
        });
        
        try {
          final items = await invoiceService.getInvoiceItems(
            companyCode: invoice.companyCode is String 
                ? int.tryParse(invoice.companyCode as String) ?? 1 
                : invoice.companyCode as int,
            invoicePreLabel: invoice.invoicePreLabel,
          );
          
          totalSynced += items.length;
        } catch (e) {
          print('⚠️ Failed to sync items for ${invoice.invoicePreLabel}: $e');
        }
      }
      
      await _loadCacheStats();
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✅ Synced $totalSynced invoice items from ${processedCount} invoices'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Invoice items sync failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
        _syncStatus = 'Ready';
      });
    }
  }
  
  Future<void> _syncQuotations() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing quotations...';
    });
    
    try {
      // Use EnhancedSyncService's proven preload method
      print('📝 Syncing quotations using EnhancedSyncService...');
      await _syncService.syncQuotations();
      
      await _loadCacheStats();
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✅ Synced ${_quotesCount} quotations'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      print('❌ Quotation sync failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Quotation sync failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
        _syncStatus = 'Ready';
      });
    }
  }
  
  Future<void> _syncQuotationItems() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing quotation items...';
    });
    
    try {
      // Use EnhancedSyncService's proven preload method
      print('📋 Syncing quotation items using EnhancedSyncService...');
      await _syncService.syncQuotations(); // This syncs both quotes and items
      
      await _loadCacheStats();
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('✅ Synced quotation items'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      print('❌ Quotation items sync failed: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Quotation items sync failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
        _syncStatus = 'Ready';
      });
    }
  }

  Future<void> _syncPLU() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing PLU codes...';
    });
    
    try {
      // Use EnhancedSyncService's proven preload method
      print('🏷️ Syncing PLU codes using EnhancedSyncService...');
      await _syncService.syncPlus();
      
      await _loadCacheStats();
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✅ Synced ${_pluCount} PLU codes'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ PLU sync failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
        _syncStatus = 'Ready';
      });
    }
  }
  
  Future<void> _syncCustomerPLU() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing customer PLU mappings...';
    });
    
    try {
      // Call the enhanced sync service method for customer PLU
      await _syncService.syncCustomerPlu();
      
      await _loadCacheStats();
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✅ Synced ${_customerPluCount} customer PLU mappings'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Customer PLU sync failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
        _syncStatus = 'Ready';
      });
    }
  }

  Future<void> _syncInvoicesBaseTables() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing invoice base tables (mp_invoice + mp_invoice_item)...';
    });

    final stopwatch = Stopwatch()..start();
    try {
      final selectedCompany = await _authService.getSelectedCompany();
      final companyCodeRaw = selectedCompany?['companyCode'] ?? 1;
      final companyCode = companyCodeRaw is String
          ? int.tryParse(companyCodeRaw) ?? 1
          : companyCodeRaw as int;

      await BaseTransactionSyncService().syncAll(companyCode: companyCode);

      stopwatch.stop();
      await _loadCacheStats();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✅ Base-table invoice sync done in ${stopwatch.elapsedMilliseconds}ms'),
            backgroundColor: Colors.blueGrey,
          ),
        );
      }
    } catch (e) {
      stopwatch.stop();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Base-table invoice sync failed: $e'),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 6),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSyncing = false;
          _syncStatus = 'Ready';
        });
      }
    }
  }

  Future<void> _syncInventoryBaseTables() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing inventory base tables (In_Stock + Uom + PLU + Location)...';
    });

    final stopwatch = Stopwatch()..start();
    try {
      final selectedCompany = await _authService.getSelectedCompany();
      final companyCodeRaw = selectedCompany?['companyCode'] ?? 1;
      final companyCode = companyCodeRaw is String
          ? int.tryParse(companyCodeRaw) ?? 1
          : companyCodeRaw as int;

      await BaseInventorySyncService().syncAll(companyCode: companyCode);

      stopwatch.stop();
      await _loadCacheStats();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('✅ Base-table inventory sync done in ${stopwatch.elapsedMilliseconds}ms'),
            backgroundColor: Colors.teal,
          ),
        );
      }
    } catch (e) {
      stopwatch.stop();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Base-table sync failed: $e'),
            backgroundColor: Colors.red,
            duration: const Duration(seconds: 6),
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSyncing = false;
          _syncStatus = 'Ready';
        });
      }
    }
  }

  Future<void> _syncInStockPLU() async {
    setState(() {
      _isSyncing = true;
      _syncStatus = 'Syncing In_Stock_PLU for barcode scanning...';
    });
    
    try {
      // Call the enhanced sync service method for In_Stock_PLU
      await _syncService.syncInStockPlu();
      
      await _loadCacheStats();
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('✅ Synced In_Stock_PLU for offline barcode scanning'),
            backgroundColor: Colors.green,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ In_Stock_PLU sync failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      setState(() {
        _isSyncing = false;
        _syncStatus = 'Ready';
      });
    }
  }
  
  Future<void> _clearImageCache() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Clear Image Cache'),
        content: Text('This will free up $_imageCacheSize of storage.\n\nImages will be re-downloaded when needed.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Clear'),
          ),
        ],
      ),
    );
    
    if (confirmed == true) {
      await _imageService.clearCache();
      await _loadCacheStats();
      
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('✅ Image cache cleared'),
            backgroundColor: Colors.green,
          ),
        );
      }
    }
  }

  Widget _buildUnsyncedQuotationsTable() {
    return Container(
      margin: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        children: [
          // Table Header
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              color: Colors.orange.shade100,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(8),
                topRight: Radius.circular(8),
              ),
            ),
            child: Row(
              children: [
                const Expanded(
                  flex: 3,
                  child: Text(
                    'Quote No',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                  ),
                ),
                const Expanded(
                  flex: 2,
                  child: Text(
                    'Customer',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                  ),
                ),
                const Expanded(
                  flex: 2,
                  child: Text(
                    'Amount',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                    ),
                    textAlign: TextAlign.right,
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  width: 24,
                  alignment: Alignment.center,
                  child: const Text(
                    'Status',
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 10,
                    ),
                  ),
                ),
              ],
            ),
          ),
          // Table Rows
          _unsyncedQuotations.isEmpty
              ? Padding(
                  padding: const EdgeInsets.all(16),
                  child: Center(
                    child: Column(
                      children: [
                        Icon(
                          Icons.check_circle_outline,
                          size: 48,
                          color: Colors.green.shade400,
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'All quotations are synced!',
                          style: TextStyle(
                            fontSize: 14,
                            color: Colors.grey.shade600,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'No pending quotations to upload',
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.grey.shade500,
                          ),
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.separated(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: _unsyncedQuotations.length,
                  separatorBuilder: (context, index) => Divider(
                    height: 1,
                    color: Colors.grey.shade200,
                  ),
                  itemBuilder: (context, index) {
                    final quotation = _unsyncedQuotations[index];
                    return Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      child: Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: Text(
                              quotation.quotePreLabel,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Expanded(
                            flex: 2,
                            child: Text(
                              quotation.customer ?? 'N/A',
                              style: const TextStyle(fontSize: 11),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          Expanded(
                            flex: 2,
                            child: Text(
                              'RM ${(quotation.netAmount ?? 0).toStringAsFixed(2)}',
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                              textAlign: TextAlign.right,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            width: 24,
                            height: 24,
                            decoration: BoxDecoration(
                              color: Colors.orange.shade600,
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.schedule,
                              size: 14,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
        ],
      ),
    );
  }
}

/// Full Sync Progress Dialog
class _FullSyncProgressDialog extends StatefulWidget {
  final EnhancedSyncService syncService;
  
  const _FullSyncProgressDialog({required this.syncService});
  
  @override
  State<_FullSyncProgressDialog> createState() => _FullSyncProgressDialogState();
}

class _FullSyncProgressDialogState extends State<_FullSyncProgressDialog> {
  StreamSubscription? _progressSubscription;
  int _currentStep = 0;
  int _totalSteps = 10;
  String _currentStepName = 'Initializing...';
  String _status = 'running';
  String? _errorMessage;
  
  @override
  void initState() {
    super.initState();
    _startSync();
  }
  
  void _startSync() {
    // Listen to progress updates
    _progressSubscription = widget.syncService.syncProgress.listen(
      (progress) {
        if (mounted) {
          setState(() {
            _currentStep = progress.currentStep;
            _totalSteps = progress.totalSteps;
            _currentStepName = progress.stepName;
            _status = progress.status;
            _errorMessage = progress.errorMessage;
          });
          
          // Close dialog when completed
          if (progress.status == 'completed' && progress.currentStep == progress.totalSteps) {
            Future.delayed(const Duration(milliseconds: 500), () {
              if (mounted) {
                Navigator.of(context).pop();
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('✅ Full sync completed successfully'),
                    backgroundColor: Colors.green,
                    duration: Duration(seconds: 3),
                  ),
                );
              }
            });
          }
        }
      },
      onError: (error) {
        if (mounted) {
          setState(() {
            _status = 'failed';
            _errorMessage = error.toString();
          });
        }
      },
    );
    
    // Start the sync
    widget.syncService.performFullSync().catchError((error) {
      if (mounted) {
        setState(() {
          _status = 'failed';
          _errorMessage = error.toString();
        });
        
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('❌ Sync failed: $error'),
            backgroundColor: Colors.red,
          ),
        );
      }
    });
  }
  
  @override
  void dispose() {
    _progressSubscription?.cancel();
    super.dispose();
  }
  
  @override
  Widget build(BuildContext context) {
    final progress = _currentStep / _totalSteps;
    
    return WillPopScope(
      onWillPop: () async => _status == 'failed', // Only allow back if failed
      child: Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Header
              Row(
                children: [
                  Icon(
                    _status == 'failed' ? Icons.error : Icons.sync,
                    color: _status == 'failed' ? Colors.red : Colors.blue,
                    size: 32,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      _status == 'failed' ? 'Sync Failed' : 'Syncing Data',
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 24),
              
              // Progress Bar
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: LinearProgressIndicator(
                  value: progress,
                  minHeight: 8,
                  backgroundColor: Colors.grey.shade200,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    _status == 'failed' ? Colors.red : Colors.blue,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              
              // Step Info
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Step $_currentStep of $_totalSteps',
                    style: TextStyle(
                      fontSize: 14,
                      color: Colors.grey.shade600,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  Text(
                    '${(progress * 100).toInt()}%',
                    style: TextStyle(
                      fontSize: 14,
                      color: Colors.grey.shade600,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              
              // Current Step Name
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(
                  children: [
                    if (_status == 'running') ...[
                      SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          valueColor: AlwaysStoppedAnimation<Color>(Colors.blue.shade700),
                        ),
                      ),
                      const SizedBox(width: 12),
                    ],
                    if (_status == 'completed') ...[
                      Icon(Icons.check_circle, color: Colors.green, size: 16),
                      const SizedBox(width: 12),
                    ],
                    if (_status == 'failed') ...[
                      Icon(Icons.error, color: Colors.red, size: 16),
                      const SizedBox(width: 12),
                    ],
                    Expanded(
                      child: Text(
                        _currentStepName,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: Colors.blue.shade900,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              
              // Error Message
              if (_errorMessage != null) ...[
                const SizedBox(height: 16),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Colors.red.shade50,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: Colors.red.shade200),
                  ),
                  child: Text(
                    _errorMessage!,
                    style: TextStyle(
                      fontSize: 12,
                      color: Colors.red.shade900,
                    ),
                  ),
                ),
              ],
              
              // Close Button (only show if failed)
              if (_status == 'failed') ...[
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: () => Navigator.of(context).pop(),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.red,
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    child: const Text('Close', style: TextStyle(color: Colors.white)),
                  ),
                ),
              ],
              
              // Info Text
              if (_status == 'running') ...[
                const SizedBox(height: 16),
                Text(
                  'Please wait while we sync your data...',
                  style: TextStyle(
                    fontSize: 12,
                    color: Colors.grey.shade600,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
