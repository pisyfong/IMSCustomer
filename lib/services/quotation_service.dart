import 'dart:convert';
import 'dart:async';
import 'package:http/http.dart' as http;
import 'package:isar/isar.dart';
import '../models/quotation.dart';
import '../models/quote_item.dart';
import '../main.dart';
import 'signalr_service.dart';
import 'qty.dart';
import '../config/app_config.dart';
import 'location_service.dart';
import 'quotation_logger.dart';

class QuotationService {
  final SignalRService signalRService;

  QuotationService(this.signalRService);

  /// Create a new quotation (offline-first)
  Future<Quotation> createQuotation({
    required int companyCode,
    required String quotePreLabel,
    required String customer,
    DateTime? quoteDate,
    String? term,
    DateTime? quoteExpiry,
    String? status,
    Map<String, dynamic>? additionalData,
  }) async {
    final quotationDate = quoteDate ?? DateTime.now();
    final quotationStatus = status ?? 'A'; // A = Active (matches existing server-side convention)
    
    // STEP 1: Log quotation creation BEFORE saving to database
    await QuotationLogger.logQuotationCreation(
      companyCode: companyCode,
      quotePreLabel: quotePreLabel,
      customer: customer,
      quoteDate: quotationDate,
      quoteExpiry: quoteExpiry,
      status: quotationStatus,
      term: term,
      additionalData: additionalData,
    );
    
    // STEP 2: Create quotation object
    final quotation = Quotation()
      ..companyCode = companyCode
      ..quotePreLabel = quotePreLabel
      ..customer = customer
      ..quoteDate = quotationDate
      ..term = term
      ..quoteExpiry = quoteExpiry
      ..status = quotationStatus
      ..addedDate = DateTime.now()
      ..isSynced = false; // Mark as not synced

    // Apply additional data if provided
    if (additionalData != null) {
      _applyAdditionalData(quotation, additionalData);
    }

    // STEP 3: Save to database (after logging)
    await isar.writeTxn(() async {
      await isar.quotations.put(quotation);
    });

    print('📝 QUOTATION: Created new quotation ${quotation.quotePreLabel} (logged & saved offline)');
    return quotation;
  }

  /// Update an existing quotation
  Future<void> updateQuotation(Quotation quotation) async {
    quotation.isSynced = false; // Mark as not synced after update
    quotation.lastWriteTimeStamp = DateTime.now();

    await isar.writeTxn(() async {
      await isar.quotations.put(quotation);
    });

    print('📝 QUOTATION: Updated quotation ${quotation.quotePreLabel} (marked as not synced)');
  }

  /// Get quotation by company code and quote prelabel
  Future<Quotation?> getQuotation(int companyCode, String quotePreLabel) async {
    return await isar.quotations
        .filter()
        .companyCodeEqualTo(companyCode)
        .quotePreLabelEqualTo(quotePreLabel)
        .findFirst();
  }

  /// Get all quotations for a company
  Future<List<Quotation>> getQuotations({
    required int companyCode,
    String? customer,
    String? status,
    int limit = 100,
    int offset = 0,
  }) async {
    var query = isar.quotations
        .filter()
        .companyCodeEqualTo(companyCode);

    if (customer != null && customer.isNotEmpty) {
      query = query.customerEqualTo(customer);
    }

    if (status != null && status.isNotEmpty) {
      query = query.statusEqualTo(status);
    }

    return await query
        .sortByQuoteDateDesc()
        .offset(offset)
        .limit(limit)
        .findAll();
  }

  /// Get unsynced quotations
  Future<List<Quotation>> getUnsyncedQuotations() async {
    return await isar.quotations
        .filter()
        .isSyncedEqualTo(false)
        .findAll();
  }

  /// Sync a specific subset of quotations (by quotePreLabel) to the server.
  /// Used by the Pending Uploads page to upload only the user-selected quotes.
  Future<Map<String, dynamic>> syncQuotationsByPreLabels(
      List<String> preLabels) async {
    if (preLabels.isEmpty) {
      return {
        'total': 0,
        'synced': 0,
        'skipped': 0,
        'failed': 0,
        'details': <Map<String, dynamic>>[],
      };
    }
    final all = await getUnsyncedQuotations();
    final wanted = preLabels.toSet();
    final filtered = all.where((q) => wanted.contains(q.quotePreLabel)).toList();
    return _syncQuotationsList(filtered);
  }

  /// Sync unsynced quotations to server
  /// Returns a map with sync results for UI display
  Future<Map<String, dynamic>> syncUnsyncedQuotationsWithDetails() async {
    final unsyncedQuotations = await getUnsyncedQuotations();
    return _syncQuotationsList(unsyncedQuotations);
  }

  Future<Map<String, dynamic>> _syncQuotationsList(
      List<Quotation> unsyncedQuotations) async {
    final results = <String, dynamic>{
      'total': unsyncedQuotations.length,
      'synced': 0,
      'skipped': 0,
      'failed': 0,
      'details': <Map<String, dynamic>>[],
    };
    
    if (unsyncedQuotations.isEmpty) {
      return results;
    }

    int syncedCount = 0;

    for (final quotation in unsyncedQuotations) {
      try {
        print('🔍 QUOTATION SYNC: Processing quotation ${quotation.quotePreLabel} (Company: ${quotation.companyCode})');
        
        // Query items using where() to avoid filter() caching issues
        // Get ALL items first, then filter in memory for guaranteed fresh data
        final allItemsForCompany = await isar.quoteItems
            .where()
            .findAll();
        
        // Debug: Show what's actually in the database
        print('🔍 DEBUG: All items in DB: ${allItemsForCompany.length}');
        if (allItemsForCompany.isNotEmpty) {
          final sampleItems = allItemsForCompany.take(3);
          for (final item in sampleItems) {
            print('   Sample: Company=${item.companyCode}, Quote="${item.quotePreLabel}", SKU=${item.skuNo}');
          }
        }
        
        // Filter in memory to avoid Isar query cache issues
        final quotationItems = allItemsForCompany
            .where((item) => 
                item.companyCode == quotation.companyCode && 
                item.quotePreLabel == quotation.quotePreLabel)
            .toList();
        
        // Sort by sequence number
        quotationItems.sort((a, b) => a.sequenceNo.compareTo(b.sequenceNo));
        
        print('🔍 QUOTATION SYNC: Found ${quotationItems.length} items for ${quotation.quotePreLabel} (Total in DB: ${allItemsForCompany.length})');
        print('🔍 QUOTATION SYNC: Looking for Company=${quotation.companyCode}, Quote="${quotation.quotePreLabel}"');
        
        if (quotationItems.isEmpty) {
          results['skipped']++;
          results['details'].add({
            'quote': quotation.quotePreLabel,
            'status': 'SKIPPED',
            'reason': 'No items found in database',
            'totalItemsInDb': allItemsForCompany.length,
            'companyCode': quotation.companyCode,
          });
          continue; // Skip to next quotation instead of syncing header without items
        }
        
        // Prepare quotation data - flatten structure (Node.js expects fields directly in req.body)
        final quotationData = quotation.toJson();
        
        // Send to server via HTTP API
        final apiUrl = '${AppConfig.apiBaseUrl}/api/quotations';
        final jsonBody = jsonEncode(quotationData);
        print('📤 Sending quotation ${quotation.quotePreLabel} with ${quotationItems.length} items to: $apiUrl');
        print('📦 Request body (first 500 chars): ${jsonBody.length > 500 ? jsonBody.substring(0, 500) : jsonBody}');
        print('📦 Body length: ${jsonBody.length} chars, Company_Code: ${quotationData['Company_Code']}');
        
        final response = await http.post(
          Uri.parse(apiUrl),
          headers: AppConfig.apiHeaders,
          body: jsonEncode(quotationData),
        );

        if (response.statusCode == 200) {
          print('✅ QUOTATION SYNC: Quotation header synced successfully for ${quotation.quotePreLabel}');
          
          // Now sync the quotation items
          if (quotationItems.isNotEmpty) {
            print('📤 QUOTATION SYNC: Now syncing ${quotationItems.length} items for quotation ${quotation.quotePreLabel}');
            
            final itemsApiUrl = '${AppConfig.apiBaseUrl}/api/quotation-items';
            final itemsData = {
              'items': quotationItems.map((item) => item.toJson()).toList(),
            };
            
            print('📦 QUOTATION SYNC: Items payload: ${jsonEncode(itemsData).substring(0, 200)}...');
            
            final itemsPayload = jsonEncode(itemsData);
            
            final itemsResponse = await http.post(
              Uri.parse(itemsApiUrl),
              headers: AppConfig.apiHeaders,
              body: itemsPayload,
            );
            
            if (itemsResponse.statusCode == 200) {
              print('✅ QUOTATION SYNC: Successfully synced ${quotationItems.length} items for ${quotation.quotePreLabel}');
              print('📦 Server response: ${itemsResponse.body}');
            } else {
              print('❌ QUOTATION SYNC: Failed to sync items for ${quotation.quotePreLabel}');
              print('❌ Status: ${itemsResponse.statusCode}');
              print('❌ Response: ${itemsResponse.body}');
              // Don't fail the whole sync if items fail - quotation header is already saved
            }
          } else {
            print('⚠️ QUOTATION SYNC: Skipping item sync - no items found in local database for ${quotation.quotePreLabel}');
          }
          
          // Mark as synced
          quotation.isSynced = true;
          quotation.lastSyncAttempt = DateTime.now();
          quotation.syncError = null;

          await isar.writeTxn(() async {
            await isar.quotations.put(quotation);
          });

          syncedCount++;
          results['synced']++;
          
          // Get first item details for debugging
          String itemDebug = '';
          if (quotationItems.isNotEmpty) {
            final firstItem = quotationItems.first;
            itemDebug = 'First item: SKU=${firstItem.skuNo}, Qty=${firstItem.quoteQuantity}, Price=${firstItem.unitPrice}';
          }
          
          results['details'].add({
            'quote': quotation.quotePreLabel,
            'status': 'SUCCESS',
            'itemsSynced': quotationItems.length,
            'itemDebug': itemDebug,
          });
          print('✅ QUOTATION SYNC: Synced quotation ${quotation.quotePreLabel}');
        } else {
          throw Exception('Server returned ${response.statusCode}: ${response.body}');
        }
      } catch (e) {
        results['failed']++;
        results['details'].add({
          'quote': quotation.quotePreLabel,
          'status': 'FAILED',
          'error': e.toString(),
        });
        print('❌ QUOTATION SYNC: Failed to sync quotation ${quotation.quotePreLabel}: $e');
        
        // Check if this is a duplicate key violation (PRIMARY KEY constraint)
        if (e.toString().contains('PRIMARY KEY constraint') || 
            e.toString().contains('PK_MP_Quote') ||
            e.toString().contains('duplicate key')) {
          
          print('🔍 QUOTATION SYNC: Detected duplicate key error for ${quotation.quotePreLabel}');
          
          // Log the complete quotation details to text file for manual review
          await _logDuplicateQuotationDetails(quotation, e.toString());
          
          // Remove the local unsynced quotation to prevent endless sync failures
          await isar.writeTxn(() async {
            await isar.quotations.delete(quotation.id);
          });
          
          syncedCount++; // Count as synced to prevent re-processing
          print('✅ QUOTATION SYNC: Logged and removed duplicate quotation ${quotation.quotePreLabel}');
        } else {
          // Update sync error for other types of errors
          quotation.lastSyncAttempt = DateTime.now();
          quotation.syncError = e.toString();

          await isar.writeTxn(() async {
            await isar.quotations.put(quotation);
          });
        }
      }
    }

    print('📝 QUOTATION SYNC: Successfully synced $syncedCount/${unsyncedQuotations.length} quotations');
    return results;
  }
  
  /// Legacy method for backward compatibility
  Future<int> syncUnsyncedQuotations() async {
    final results = await syncUnsyncedQuotationsWithDetails();
    return results['synced'] as int;
  }

  /// Fetch quotations from server and store locally
  Future<List<Quotation>> fetchQuotationsFromServer({
    required int companyCode,
    String? customer,
    DateTime? fromDate,
    DateTime? toDate,
  }) async {
    try {
      print('🌐 QUOTATION: Fetching quotations from server...');

      // Build query parameters
      final queryParams = <String, String>{
        'companyCode': companyCode.toString(),
      };
      if (customer != null) queryParams['customer'] = customer;
      if (fromDate != null) queryParams['fromDate'] = fromDate.toIso8601String();
      if (toDate != null) queryParams['toDate'] = toDate.toIso8601String();

      final uri = Uri.parse('${AppConfig.apiBaseUrl}/api/quotations').replace(queryParameters: queryParams);
      print('📤 Fetching from: $uri');

      final response = await http.get(uri);

      if (response.statusCode != 200) {
        throw Exception('Server returned ${response.statusCode}: ${response.body}');
      }

      final List<dynamic> result = jsonDecode(response.body) as List<dynamic>;

      if (result.isEmpty) {
        print('📝 QUOTATION: No quotations received from server');
        return [];
      }

      final quotations = result
          .map((json) => Quotation.fromJson(json as Map<String, dynamic>))
          .toList();

      // Save to local database
      await isar.writeTxn(() async {
        for (final quotation in quotations) {
          // Check if quotation already exists
          final existing = await isar.quotations
              .filter()
              .companyCodeEqualTo(quotation.companyCode)
              .quotePreLabelEqualTo(quotation.quotePreLabel)
              .findFirst();

          if (existing != null) {
            // Update existing quotation (keep local ID)
            quotation.id = existing.id;
            // If local version is not synced, keep it unsynced
            if (!existing.isSynced) {
              quotation.isSynced = false;
            }
          }

          await isar.quotations.put(quotation);
        }
      });

      print('✅ QUOTATION: Saved ${quotations.length} quotations to local database');
      return quotations;
    } catch (e) {
      print('❌ QUOTATION: Error fetching from server: $e');
      rethrow;
    }
  }

  /// Get quotation items for a specific quotation
  Future<List<QuoteItem>> getQuotationItems({
    required int companyCode,
    required String quotePreLabel,
  }) async {
    try {
      final items = await isar.quoteItems
          .filter()
          .companyCodeEqualTo(companyCode)
          .quotePreLabelEqualTo(quotePreLabel)
          .findAll();
      
      // Sort by sequence number
      items.sort((a, b) => a.sequenceNo.compareTo(b.sequenceNo));
      
      print('📝 QUOTATION ITEMS: Found ${items.length} items for $quotePreLabel');
      return items;
    } catch (e) {
      print('❌ QUOTATION ITEMS: Error getting items: $e');
      return [];
    }
  }

  /// Update a quotation item
  Future<void> updateQuotationItem(QuoteItem item) async {
    try {
      await isar.writeTxn(() async {
        await isar.quoteItems.put(item);
      });
      
      // Mark the parent quotation as unsynced
      final quotation = await isar.quotations
          .filter()
          .companyCodeEqualTo(item.companyCode)
          .quotePreLabelEqualTo(item.quotePreLabel)
          .findFirst();
      
      if (quotation != null) {
        quotation.isSynced = false;
        quotation.lastWriteTimeStamp = DateTime.now();
        await isar.writeTxn(() async {
          await isar.quotations.put(quotation);
        });
      }
      
      print('📝 QUOTATION ITEM: Updated item ${item.sequenceNo} for ${item.quotePreLabel}');
    } catch (e) {
      print('❌ QUOTATION ITEM: Error updating item: $e');
      rethrow;
    }
  }

  /// Delete a quotation item
  Future<void> deleteQuotationItem(QuoteItem item) async {
    try {
      await isar.writeTxn(() async {
        await isar.quoteItems.delete(item.id);
      });
      
      // Mark the parent quotation as unsynced and update totals
      final quotation = await isar.quotations
          .filter()
          .companyCodeEqualTo(item.companyCode)
          .quotePreLabelEqualTo(item.quotePreLabel)
          .findFirst();
      
      if (quotation != null) {
        quotation.isSynced = false;
        quotation.lastWriteTimeStamp = DateTime.now();
        
        // Recalculate totals
        final remainingItems = await getQuotationItems(
          companyCode: item.companyCode,
          quotePreLabel: item.quotePreLabel,
        );
        
        double totalQty = 0;
        double netAmount = 0;
        for (final i in remainingItems) {
          totalQty += i.quoteQuantity ?? 0;
          netAmount += i.netAmount ?? 0;
        }
        
        quotation.totalQuoteQuantity = totalQty;
        quotation.totalQuoteItem = remainingItems.length;
        quotation.netAmount = netAmount;
        quotation.grossAmount = netAmount;
        
        await isar.writeTxn(() async {
          await isar.quotations.put(quotation);
        });
      }
      
      print('📝 QUOTATION ITEM: Deleted item ${item.sequenceNo} from ${item.quotePreLabel}');
    } catch (e) {
      print('❌ QUOTATION ITEM: Error deleting item: $e');
      rethrow;
    }
  }

  /// Add a new item to an existing quotation
  Future<void> addQuotationItem({
    required int companyCode,
    required String quotePreLabel,
    required int skuNo,
    required String uom,
    required double quantity,
    required double unitPrice,
    String? pluNo,
    String? remark,
  }) async {
    try {
      // Get existing items to determine next sequence number
      final existingItems = await getQuotationItems(
        companyCode: companyCode,
        quotePreLabel: quotePreLabel,
      );
      
      final nextSequence = existingItems.isEmpty 
          ? 1 
          : existingItems.map((i) => i.sequenceNo).reduce((a, b) => a > b ? a : b) + 1;
      
      final netAmount = quantity * unitPrice;
      
      final newItem = QuoteItem()
        ..companyCode = companyCode
        ..quotePreLabel = quotePreLabel
        ..sequenceNo = nextSequence
        ..skuNo = skuNo
        ..uom = uom
        ..quoteQuantity = quantity
        ..unitPrice = unitPrice
        ..netAmount = netAmount
        ..pluNo = pluNo
        ..remark = remark
        ..status = 'A'
        ..addedDate = DateTime.now();
      
      await isar.writeTxn(() async {
        await isar.quoteItems.put(newItem);
      });
      
      // Mark the parent quotation as unsynced and update totals
      final quotation = await isar.quotations
          .filter()
          .companyCodeEqualTo(companyCode)
          .quotePreLabelEqualTo(quotePreLabel)
          .findFirst();
      
      if (quotation != null) {
        quotation.isSynced = false;
        quotation.lastWriteTimeStamp = DateTime.now();
        
        // Recalculate totals
        final allItems = await getQuotationItems(
          companyCode: companyCode,
          quotePreLabel: quotePreLabel,
        );
        
        double totalQty = 0;
        double totalNetAmount = 0;
        for (final i in allItems) {
          totalQty += i.quoteQuantity ?? 0;
          totalNetAmount += i.netAmount ?? 0;
        }
        
        quotation.totalQuoteQuantity = totalQty;
        quotation.totalQuoteItem = allItems.length;
        quotation.netAmount = totalNetAmount;
        quotation.grossAmount = totalNetAmount;
        
        await isar.writeTxn(() async {
          await isar.quotations.put(quotation);
        });
      }
      
      print('📝 QUOTATION ITEM: Added new item SKU $skuNo to $quotePreLabel');
    } catch (e) {
      print('❌ QUOTATION ITEM: Error adding item: $e');
      rethrow;
    }
  }

  /// Recalculate and update quotation totals based on items
  Future<void> recalculateQuotationTotals({
    required int companyCode,
    required String quotePreLabel,
  }) async {
    try {
      final items = await getQuotationItems(
        companyCode: companyCode,
        quotePreLabel: quotePreLabel,
      );
      
      double totalQty = 0;
      double netAmount = 0;
      for (final item in items) {
        totalQty += item.quoteQuantity ?? 0;
        netAmount += item.netAmount ?? 0;
      }
      
      final quotation = await isar.quotations
          .filter()
          .companyCodeEqualTo(companyCode)
          .quotePreLabelEqualTo(quotePreLabel)
          .findFirst();
      
      if (quotation != null) {
        quotation.totalQuoteQuantity = totalQty;
        quotation.totalQuoteItem = items.length;
        quotation.netAmount = netAmount;
        quotation.grossAmount = netAmount;
        quotation.isSynced = false;
        quotation.lastWriteTimeStamp = DateTime.now();
        
        await isar.writeTxn(() async {
          await isar.quotations.put(quotation);
        });
        
        print('📝 QUOTATION: Recalculated totals for $quotePreLabel - ${items.length} items, RM $netAmount');
      }
    } catch (e) {
      print('❌ QUOTATION: Error recalculating totals: $e');
      rethrow;
    }
  }

  /// Delete a quotation and its items
  Future<void> deleteQuotation(int quotationId) async {
    await isar.writeTxn(() async {
      // Get the quotation to find its prelabel and company code
      final quotation = await isar.quotations.get(quotationId);
      if (quotation != null) {
        // Delete associated items first
        final items = await isar.quoteItems
            .filter()
            .companyCodeEqualTo(quotation.companyCode)
            .quotePreLabelEqualTo(quotation.quotePreLabel)
            .findAll();
        
        if (items.isNotEmpty) {
          final itemIds = items.map((item) => item.id).toList();
          await isar.quoteItems.deleteAll(itemIds);
          print('📝 QUOTATION: Deleted ${items.length} items for quotation ${quotation.quotePreLabel}');
        }
      }
      
      // Delete the quotation
      await isar.quotations.delete(quotationId);
    });
    print('📝 QUOTATION: Deleted quotation with ID $quotationId');
  }

  /// Apply additional data to quotation
  void _applyAdditionalData(Quotation quotation, Map<String, dynamic> data) {
    if (data.containsKey('masterPreLabel')) quotation.masterPreLabel = data['masterPreLabel'];
    if (data.containsKey('ref1')) quotation.ref1 = data['ref1'];
    if (data.containsKey('ref2')) quotation.ref2 = data['ref2'];
    if (data.containsKey('ref3')) quotation.ref3 = data['ref3'];
    if (data.containsKey('ref4')) quotation.ref4 = data['ref4'];
    if (data.containsKey('ref5')) quotation.ref5 = data['ref5'];
    if (data.containsKey('remark1')) quotation.remark1 = data['remark1'];
    if (data.containsKey('remark2')) quotation.remark2 = data['remark2'];
    if (data.containsKey('currency')) quotation.currency = data['currency'];
    if (data.containsKey('rate')) quotation.rate = data['rate'];
    if (data.containsKey('locationCode')) quotation.locationCode = data['locationCode'];
    if (data.containsKey('projectCode')) quotation.projectCode = data['projectCode'];
    if (data.containsKey('quotedBy')) quotation.quotedBy = data['quotedBy'];
    if (data.containsKey('representativeId')) quotation.representativeId = data['representativeId'] as int?;
    // The issuing entity. `Quotation.toJson` already sends it as
    // `Alternate_Company`; it was simply never being set, so every SQ this app
    // created left the column blank while all 187,320 legacy quotes carry one.
    if (data.containsKey('alternateCompany')) {
      final v = (data['alternateCompany'] ?? '').toString().trim();
      quotation.alternateCompany = v.isEmpty ? null : v;
    }
    if (data.containsKey('alternateDoc')) {
      final v = (data['alternateDoc'] ?? '').toString().trim();
      quotation.alternateDoc = v.isEmpty ? null : v;
    }
    if (data.containsKey('attentionRemark')) quotation.attentionRemark = data['attentionRemark'];
    if (data.containsKey('latitude')) quotation.latitude = data['latitude'];
    if (data.containsKey('longitude')) quotation.longitude = data['longitude'];
    
    // Add total fields
    if (data.containsKey('totalQuoteQuantity')) quotation.totalQuoteQuantity = data['totalQuoteQuantity'];
    if (data.containsKey('totalQuoteItem')) quotation.totalQuoteItem = data['totalQuoteItem'];
    if (data.containsKey('grossAmount')) quotation.grossAmount = data['grossAmount'];
    if (data.containsKey('totalDiscountAmount')) quotation.totalDiscountAmount = data['totalDiscountAmount'] ?? 0.0;
    if (data.containsKey('totalTaxAmount')) quotation.totalTaxAmount = data['totalTaxAmount'] ?? 0.0;
    if (data.containsKey('gstAmount')) quotation.gstAmount = data['gstAmount'];
    if (data.containsKey('totalAmountB4Gst')) quotation.totalAmountB4Gst = data['totalAmountB4Gst'];
    if (data.containsKey('netAmount')) quotation.netAmount = data['netAmount'];
    if (data.containsKey('otherCharges')) quotation.otherCharges = data['otherCharges'] ?? 0.0;
    if (data.containsKey('roundingDiscount')) quotation.roundingDiscount = data['roundingDiscount'] ?? 0.0;
    if (data.containsKey('addedBy')) quotation.addedBy = data['addedBy'];
  }

  /// Calculate totals for a quotation based on its items
  Future<void> calculateQuotationTotals(Quotation quotation, List<dynamic> items) async {
    double totalQuantity = 0;
    int totalItems = 0;
    double grossAmount = 0;
    double totalDiscountAmount = 0;
    double totalTaxAmount = 0;

    for (final item in items) {
      totalQuantity += (item['quantity'] ?? 0.0) as double;
      totalItems++;
      grossAmount += (item['amount'] ?? 0.0) as double;
      totalDiscountAmount += (item['discountAmount'] ?? 0.0) as double;
      totalTaxAmount += (item['taxAmount'] ?? 0.0) as double;
    }

    quotation.totalQuoteQuantity = totalQuantity;
    quotation.totalQuoteItem = totalItems;
    quotation.grossAmount = grossAmount;
    quotation.totalDiscountAmount = totalDiscountAmount;
    quotation.totalTaxAmount = totalTaxAmount;
    quotation.gstAmount = totalTaxAmount;
    quotation.totalAmountB4Gst = grossAmount - totalDiscountAmount;
    quotation.netAmount = (grossAmount - totalDiscountAmount) + totalTaxAmount + (quotation.otherCharges ?? 0);

    await updateQuotation(quotation);
  }

  /// Save quotation items (offline-first: local then server)
  Future<bool> saveQuotationItems({
    required int companyCode,
    required String quotePreLabel,
    required List<Map<String, dynamic>> items,
  }) async {
    try {
      print('📝 QUOTATION ITEMS: Saving ${items.length} items for $quotePreLabel');
      
      // First, save items locally (offline-first pattern)
      await _saveQuotationItemsLocally(
        companyCode: companyCode,
        quotePreLabel: quotePreLabel,
        items: items,
      );
      print('✅ QUOTATION ITEMS: Saved ${items.length} items locally');
      
      // Then try to sync to server
      bool serverSaved = false;
      try {
        serverSaved = await _saveQuotationItemsToServer(
          companyCode: companyCode,
          quotePreLabel: quotePreLabel,
          items: items,
        );
      } catch (e) {
        print('⚠️ QUOTATION ITEMS: Server sync failed, but items are saved locally: $e');
      }
      
      return true; // Always return true since local save succeeded
    } catch (e) {
      print('❌ QUOTATION ITEMS: Error saving items: $e');
      return false;
    }
  }

  /// Coerces a quantity out of a checkout map.
  ///
  /// These maps are assembled by hand in several places and a field may arrive
  /// as int, double, String or simply missing. Anything unreadable becomes 0
  /// rather than null — a quantity column the server writes as Decimal cannot
  /// take null, and a silent 0 is the same as the field not being entered.
  static double _num(dynamic v) {
    if (v == null) return 0.0;
    if (v is num) return v.toDouble();
    return double.tryParse(v.toString()) ?? 0.0;
  }

  /// A quantity on its way into an SQ line.
  ///
  /// The last gate before the values leave the device. The columns behind
  /// these are `decimal(18,4)`, so they would happily accept 2.499999 from a
  /// float sum — and then the cart would show 2.50 while the SQ carried
  /// something else. Rounding here means the order that gets stored is the
  /// order that was on screen.
  static double _qty(dynamic v) => Qty.round(_num(v));

  /// Price of one base unit, derived from the pack price and the factor.
  static double _basicPrice(dynamic unitPrice, dynamic factor) {
    final price = _num(unitPrice);
    final f = _num(factor);
    return f > 0 ? price / f : price;
  }

  /// Save quotation items to local database
  Future<void> _saveQuotationItemsLocally({
    required int companyCode,
    required String quotePreLabel,
    required List<Map<String, dynamic>> items,
  }) async {
    // Same location the server copy gets — see _saveQuotationItemsToServer.
    final locationCode = await LocationService().selectedCode();

    // STEP 1: Log quotation items BEFORE saving to database
    await QuotationLogger.logQuotationItems(
      companyCode: companyCode,
      quotePreLabel: quotePreLabel,
      items: items,
    );
    
    // STEP 2: Convert cart items to QuoteItem objects
    final quoteItems = items.asMap().entries.map((entry) {
      final index = entry.key;
      final item = entry.value;
      
      final quantity = _qty(item['quantity']);
      final unitPrice = item['unitPrice'] ?? item['price'] ?? 0.0;
      final foc = _qty(item['foc']);
      final quantityLoose = _qty(item['quantityLoose']);
      final focLoose = _qty(item['focLoose']);

      final quoteItem = QuoteItem()
        ..companyCode = companyCode
        ..quotePreLabel = quotePreLabel
        // Local ordering only. The real Sequence_No arrives on the next
        // sync-down, once the server has drawn it from the counter.
        ..sequenceNo = index + 1
        ..itemSequence = index + 1
        ..skuNo = item['skuNo'] ?? item['sku_no'] ?? 0
        ..uom = item['uom'] ?? 'PCS'
        ..factor = item['factor'] ?? 1.0
        ..status = 'A'
        ..quoteQuantity = quantity
        ..quoteQuantityLoose = quantityLoose
        ..quoteFoc = foc
        ..quoteFocLoose = focLoose
        ..unitPrice = unitPrice
        // Price of a single base unit, not a repeat of the pack price. The
        // two are only equal when Factor is 1, and the SI conversion prices
        // loose lines off this column.
        ..unitPriceBasic = _basicPrice(unitPrice, item['factor'])
        ..unitDiscountRate = 0.0
        ..unitDiscountAmount = 0.0
        ..taxRate = 0.0
        ..taxAmount = 0.0
        ..netAmount = item['amount'] ?? (quantity * unitPrice)
        ..pluNo = item['pluNo'] ?? item['plu_no']
        ..remark = (item['remark'] as String?)?.trim().isNotEmpty == true
            ? (item['remark'] as String).trim()
            : null
        ..locationCode = item['locationCode'] as String? ?? locationCode
        ..quoteQuantityOri = quantity
        ..unitPriceOri = unitPrice
        ..quantityOriginal = quantity
        ..addedDate = DateTime.now()
        // Set balance quantities to order quantities for tracking
        ..balanceQuantity = quantity
        ..balanceQuantityLoose = quantityLoose
        ..balanceFoc = foc
        ..balanceFocLoose = focLoose;
      
      return quoteItem;
    }).toList();

    // STEP 3: Save to local database (after logging)
    print('💾 QUOTATION ITEMS: Saving ${quoteItems.length} items to database for $quotePreLabel');
    print('💾 QUOTATION ITEMS: Company=$companyCode, Quote=$quotePreLabel');
    
    await isar.writeTxn(() async {
      // Clear existing items for this quotation to avoid duplicates
      final existingItems = await isar.quoteItems
          .filter()
          .companyCodeEqualTo(companyCode)
          .quotePreLabelEqualTo(quotePreLabel)
          .findAll();
      
      if (existingItems.isNotEmpty) {
        print('💾 QUOTATION ITEMS: Deleting ${existingItems.length} existing items first');
        final idsToDelete = existingItems.map((item) => item.id).toList();
        await isar.quoteItems.deleteAll(idsToDelete);
      }
      
      // Save new items
      print('💾 QUOTATION ITEMS: Inserting ${quoteItems.length} new items');
      await isar.quoteItems.putAll(quoteItems);
      print('✅ QUOTATION ITEMS: Items saved to database');
    });
    
    // STEP 4: Verify items were saved
    final verifyItems = await isar.quoteItems
        .filter()
        .companyCodeEqualTo(companyCode)
        .quotePreLabelEqualTo(quotePreLabel)
        .findAll();
    print('✅ QUOTATION ITEMS: Verification - Found ${verifyItems.length} items in database for $quotePreLabel');
    
    if (verifyItems.length != quoteItems.length) {
      print('⚠️ QUOTATION ITEMS: WARNING - Expected ${quoteItems.length} items but found ${verifyItems.length}!');
    }
  }

  /// Save quotation items to server
  Future<bool> _saveQuotationItemsToServer({
    required int companyCode,
    required String quotePreLabel,
    required List<Map<String, dynamic>> items,
  }) async {
    // The location the operator is working in. Was hardcoded 'FST', which
    // stamped every line for every customer with one site's code. Null is fine
    // — the server falls back to the quote header, then the user's default
    // location — but sending it is more accurate, because the operator may
    // have switched location since the header was written.
    final locationCode = await LocationService().selectedCode();

    // Prepare items for server
    final itemsToSend = items.asMap().entries.map((entry) {
      final index = entry.key;
      final item = entry.value;
      
      final quantity = _qty(item['quantity']);
      final unitPrice = item['unitPrice'] ?? item['price'] ?? 0.0;
      final foc = _qty(item['foc']);
      final quantityLoose = _qty(item['quantityLoose']);
      final focLoose = _qty(item['focLoose']);

      return {
        'Company_Code': companyCode,
        'Quote_PreLabel': quotePreLabel,
        // The line number within this document. NOT Sequence_No — that is a
        // global running number drawn from PI_Counter 'MP_ITEM_NO' and is the
        // server's to allocate, because only it can hold the counter. Sending
        // a line index as Sequence_No is what put 1,2,3 where legacy has a
        // six-digit id, and left Item_Sequence null.
        'Item_Sequence': index + 1,
        'Sku_No': item['skuNo'] ?? item['sku_no'] ?? 0,
        'Uom': item['uom'] ?? 'PCS',
        'Factor': item['factor'] ?? 1.0,
        'Status': 'A',
        'Quote_Quantity': quantity,
        'Quote_Quantity_Loose': quantityLoose,
        'Quote_Foc': foc,
        'Quote_Foc_Loose': focLoose,
        'Balance_Quantity': quantity,
        'Balance_Quantity_Loose': quantityLoose,
        'Balance_Foc': foc,
        'Balance_Foc_Loose': focLoose,
        'Unit_Price': unitPrice,
        'Unit_Price_Basic': _basicPrice(unitPrice, item['factor']),
        'Unit_Discount_Rate': 0.0,
        'Unit_Discount_Amount': 0.0,
        'Tax_Rate': 0.0,
        'Tax_Amount': 0.0,
        'Net_Amount': item['amount'] ?? (quantity * unitPrice),
        'Plu_No': item['pluNo'] ?? item['plu_no'],
        'Remark': item['remark'],
        'Location_Code': item['locationCode'] ?? locationCode,
        'Quote_Quantity_Ori': quantity,
        'Unit_Price_Ori': unitPrice,
        'Quantity_Original': quantity,
      };
    }).toList();
    
    final apiUrl = '${AppConfig.apiBaseUrl}/api/quotation-items';
    print('📤 Sending ${itemsToSend.length} items to: $apiUrl');
    
    try {
      final response = await http.post(
        Uri.parse(apiUrl),
        headers: AppConfig.apiHeaders,
        body: jsonEncode({'items': itemsToSend}),
      ).timeout(
        const Duration(seconds: 4),
        onTimeout: () {
          print('⏱️ QUOTATION ITEMS: Request timed out after 4 seconds (likely offline)');
          throw TimeoutException('Server request timed out');
        },
      );

      if (response.statusCode == 200) {
        print('✅ QUOTATION ITEMS: Successfully synced ${items.length} items to server');
        return true;
      } else {
        print('❌ QUOTATION ITEMS: Server returned ${response.statusCode}: ${response.body}');
        return false;
      }
    } on TimeoutException {
      print('📱 QUOTATION ITEMS: Offline mode - items saved locally, will sync when online');
      return false;
    }
  }

  /// Get sync debug information for UI display
  Future<Map<String, dynamic>> getSyncDebugInfo() async {
    final unsyncedQuotations = await getUnsyncedQuotations();
    final debugInfo = <String, dynamic>{
      'totalUnsynced': unsyncedQuotations.length,
      'quotations': [],
    };
    
    for (final quotation in unsyncedQuotations) {
      final items = await getQuotationItems(
        companyCode: quotation.companyCode,
        quotePreLabel: quotation.quotePreLabel,
      );
      
      final totalItemsInDb = await isar.quoteItems.count();
      final companyItems = await isar.quoteItems
          .filter()
          .companyCodeEqualTo(quotation.companyCode)
          .findAll();
      
      debugInfo['quotations'].add({
        'quoteLabel': quotation.quotePreLabel,
        'companyCode': quotation.companyCode,
        'customer': quotation.customer,
        'itemsFound': items.length,
        'totalItemsInDb': totalItemsInDb,
        'companyItemsCount': companyItems.length,
        'status': items.isEmpty ? 'NO ITEMS' : 'OK',
      });
    }
    
    return debugInfo;
  }

  /// Get log file paths for debugging or manual recovery
  Future<Map<String, String>> getLogFilePaths() async {
    return await QuotationLogger.getLogFilePaths();
  }

  /// Generate SQL recovery script from log files
  Future<String> generateSQLRecoveryScript() async {
    return await QuotationLogger.generateSQLRecoveryScript();
  }

  /// Both backup logs verbatim, for export as a file.
  Future<String> readRawLogs() async {
    return await QuotationLogger.readRawLogs();
  }

  /// Extract the backup-log entries for specific quotations.
  Future<String> extractLogEntriesFor(String query) async {
    return await QuotationLogger.extractEntriesFor(query);
  }

  /// Clean up old log files (keep last 30 days)
  Future<void> cleanupOldLogs() async {
    await QuotationLogger.cleanupOldLogs();
  }

  /// Re-sync quotation items for quotations that were synced without items
  /// This fixes quotations that were synced before the item sync fix was implemented
  Future<int> resyncQuotationItems({DateTime? fromDate}) async {
    try {
      print('🔄 ITEM RESYNC: Starting re-sync of quotation items...');
      
      // Get all synced quotations (optionally from a specific date)
      var query = isar.quotations.filter().isSyncedEqualTo(true);
      
      if (fromDate != null) {
        query = query.and().quoteDateGreaterThan(fromDate);
      }
      
      final syncedQuotations = await query.findAll();
      
      if (syncedQuotations.isEmpty) {
        print('🔄 ITEM RESYNC: No synced quotations found to re-sync');
        return 0;
      }
      
      print('🔄 ITEM RESYNC: Found ${syncedQuotations.length} synced quotations to check');
      int resyncedCount = 0;
      
      for (final quotation in syncedQuotations) {
        try {
          // Get local quotation items
          final quotationItems = await getQuotationItems(
            companyCode: quotation.companyCode,
            quotePreLabel: quotation.quotePreLabel,
          );
          
          if (quotationItems.isEmpty) {
            print('⚠️ ITEM RESYNC: No local items found for ${quotation.quotePreLabel}, skipping');
            continue;
          }
          
          // Prepare items-only sync data
          final itemsData = {
            'quotation_id': quotation.quotePreLabel,
            'company_code': quotation.companyCode,
            'items': quotationItems.map((item) => item.toJson()).toList(),
          };
          
          // Send items to server via dedicated endpoint
          final apiUrl = '${AppConfig.apiBaseUrl}/api/quotation-items';
          print('📤 Re-syncing ${quotationItems.length} items for quotation ${quotation.quotePreLabel}');
          
          final response = await http.post(
            Uri.parse(apiUrl),
            headers: AppConfig.apiHeaders,
            body: jsonEncode(itemsData),
          );
          
          if (response.statusCode == 200) {
            resyncedCount++;
            print('✅ ITEM RESYNC: Successfully re-synced items for ${quotation.quotePreLabel}');
          } else {
            print('❌ ITEM RESYNC: Failed to re-sync items for ${quotation.quotePreLabel}: ${response.statusCode} - ${response.body}');
          }
          
          // Add small delay to avoid overwhelming server
          await Future.delayed(const Duration(milliseconds: 500));
          
        } catch (e) {
          print('❌ ITEM RESYNC: Error re-syncing items for ${quotation.quotePreLabel}: $e');
        }
      }
      
      print('🔄 ITEM RESYNC: Successfully re-synced items for $resyncedCount/${syncedQuotations.length} quotations');
      return resyncedCount;
      
    } catch (e) {
      print('❌ ITEM RESYNC: Error during re-sync process: $e');
      return 0;
    }
  }

  /// Get quotations that might be missing items on server (synced but created before fix)
  Future<List<Quotation>> getQuotationsNeedingItemResync({DateTime? beforeDate}) async {
    var query = isar.quotations.filter().isSyncedEqualTo(true);
    
    if (beforeDate != null) {
      query = query.and().quoteDateLessThan(beforeDate);
    }
    
    final quotations = await query.findAll();
    
    // Filter to only include quotations that have local items
    final quotationsWithItems = <Quotation>[];
    
    for (final quotation in quotations) {
      final items = await getQuotationItems(
        companyCode: quotation.companyCode,
        quotePreLabel: quotation.quotePreLabel,
      );
      
      if (items.isNotEmpty) {
        quotationsWithItems.add(quotation);
      }
    }
    
    return quotationsWithItems;
  }

  /// Log duplicate quotation details to text file for manual review
  Future<void> _logDuplicateQuotationDetails(Quotation quotation, String errorDetails) async {
    try {
      print('📝 DUPLICATE LOG: Logging quotation ${quotation.quotePreLabel} details for manual review');
      
      // Get quotation items
      final items = await isar.quoteItems
          .filter()
          .companyCodeEqualTo(quotation.companyCode)
          .and()
          .quotePreLabelEqualTo(quotation.quotePreLabel)
          .findAll();
      
      // Create detailed log entry
      final logEntry = {
        'timestamp': DateTime.now().toIso8601String(),
        'error_type': 'PRIMARY_KEY_VIOLATION',
        'error_details': errorDetails,
        'quotation_header': quotation.toJson(),
        'quotation_items': items.map((item) => item.toJson()).toList(),
        'items_count': items.length,
        'total_amount': quotation.netAmount,
      };
      
      // Log to dedicated duplicate quotations file
      await QuotationLogger.logDuplicateQuotation(logEntry);
      
      print('✅ DUPLICATE LOG: Logged quotation ${quotation.quotePreLabel} with ${items.length} items');
      
    } catch (e) {
      print('❌ DUPLICATE LOG: Failed to log quotation details: $e');
      // Don't throw - logging failure shouldn't break the sync process
    }
  }

}
