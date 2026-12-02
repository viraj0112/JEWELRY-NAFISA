import 'package:cached_network_image/cached_network_image.dart';
import 'package:go_router/go_router.dart';
import 'dart:ui'; // For ImageFilter
import 'package:flutter/material.dart';
import 'package:jewelry_nafisa/src/ui/screens/detail/product_browse.dart';
import 'package:jewelry_nafisa/src/services/location_service.dart';
import 'package:flutter_staggered_grid_view/flutter_staggered_grid_view.dart';
import 'package:jewelry_nafisa/src/models/jewelry_item.dart';
import 'package:jewelry_nafisa/src/models/user_profile.dart';
import 'package:jewelry_nafisa/src/providers/boards_provider.dart';
import 'package:jewelry_nafisa/src/widgets/blur_up_placeholder.dart';
import 'package:jewelry_nafisa/src/providers/user_profile_provider.dart';
import 'package:jewelry_nafisa/src/services/jewelry_service.dart';
import 'package:jewelry_nafisa/src/ui/widgets/save_to_board_dialog.dart';
import 'package:jewelry_nafisa/src/utils/share_utils.dart';

import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'dart:async' show unawaited;
import 'dart:math';
import 'package:firebase_analytics/firebase_analytics.dart';
import 'package:jewelry_nafisa/src/services/quote_service.dart';
import 'package:jewelry_nafisa/src/widgets/quote_request_dialog.dart';
import 'package:jewelry_nafisa/src/widgets/login_required_dialog.dart';
import 'package:http/http.dart' as http;
import 'dart:typed_data';
import 'package:jewelry_nafisa/src/B2BScreens/b2b_theme.dart';
import 'package:url_launcher/url_launcher.dart';

class JewelryDetailScreen extends StatefulWidget {
  final JewelryItem jewelryItem;
  final bool showFullCatalogDetails;

  const JewelryDetailScreen({
    super.key,
    required this.jewelryItem,
    this.showFullCatalogDetails = false,
  });

  @override
  State<JewelryDetailScreen> createState() => _JewelryDetailScreenState();
}

class _JewelryDetailScreenState extends State<JewelryDetailScreen> {
  final ScrollController _thumbnailScrollController = ScrollController();
  late final PageController _pageController; // Add PageController
  int _thumbnailStartIndex = 0; // Track which thumbnails to show

  final supabase = Supabase.instance.client;
  late final JewelryService _jewelryService;
  late Future<List<JewelryItem>> _similarItemsFuture;
  int _selectedImageIndex = 0;
  late List<String> _imageUrls;

  bool _detailsRevealed = false;
  JewelryItem?
      _fullProductDetails; // Store full product details after revealing
  bool _isLoadingInteraction = true;
  bool _isLiking = false;
  bool _isSaving = false;

  bool _isSharing = false;

  // Feature flag: when false, the "Donors Only" blur lock on the 2nd+ image is
  // disabled and every uploaded image is visible to all users. Flip to true to
  // restore the donor-gated behaviour. Kept as a non-const field on purpose so
  // the (now-inactive) lock branches don't trip dead-code analysis.
  final bool _donorImageLockEnabled = false;

  late final String _itemId;    // Integer PK – used for DB joins only
  late final String _itemTable;  // Table name – kept for legacy queries
  late final String? _itemUid;   // UUID uid column – used for public URLs and polymorphic tables

  String? _pinId;
  int _likeCount = 0;
  bool _userLiked = false;
  String? _shareSlug;

  static const _unlockDuration = Duration(days: 7);
  bool get _isRedirectMetal {
    final metal = widget.jewelryItem.metalType?.toLowerCase() ?? '';
    return metal.startsWith('akd-');
  }

  bool get _isInstantProduct {
    final metal = widget.jewelryItem.metalType?.toLowerCase() ?? '';
    return metal.startsWith('akd');
  }

  String get _ctaButtonText {
    return _isRedirectMetal ? 'Buy Now' : 'Know Price';
  }

  @override
  void initState() {
    super.initState();
    _itemId = widget.jewelryItem.id;
    _itemUid = widget.jewelryItem.uid;

    if (widget.jewelryItem.isDesignerProduct) {
      _itemTable = 'designerproducts';
    } else if (widget.jewelryItem.isManufacturerProduct) {
      _itemTable = 'manufacturerproducts';
    } else {
      _itemTable = 'products';
    }


    _jewelryService = JewelryService(supabase);
    // Use the images list if available, otherwise fallback to the single image
    if (widget.jewelryItem.images != null &&
        widget.jewelryItem.images!.isNotEmpty) {
      _imageUrls = widget.jewelryItem.images!;
    } else {
      _imageUrls = [widget.jewelryItem.image];
    }
    _pageController = PageController(
        initialPage: _selectedImageIndex); // Initialize PageController
    _initializeInteractionState();

    _similarItemsFuture = _jewelryService.fetchSimilarItems(
        currentItemId: _itemId,
        metalType: widget.jewelryItem.metalType,
        productType: widget.jewelryItem.productType,
        category: widget.jewelryItem.category,
        subCategory: widget.jewelryItem.subCategory,
        categories: _categoriesOf(widget.jewelryItem),
        limit: 80,
        isDesigner: widget.jewelryItem.isDesignerProduct,
        isManufacturer: widget.jewelryItem.isManufacturerProduct);

    _logView();
  } // end initState

  // All of an item's known categories, deduped, for array-overlap "More Like
  // This" matching (replaces the old category1/category2/category3 scalar
  // params - those columns are being dropped in Phase 3).
  List<String> _categoriesOf(JewelryItem item) {
    return {
      item.category,
      item.category1,
      item.category2,
      item.category3,
    }.whereType<String>().where((c) => c.isNotEmpty).toList();
  }

  @override
  void dispose() {
    _thumbnailScrollController.dispose();
    _pageController.dispose();
    super.dispose();
  }

  String _generateRandomSlug(int length) {
    const chars =
        'AaBbCcDdEeFfGgHhIiJjKkLlMmNnOoPpQqRrSsTtUuVvWwXxYyZz1234567890';
    final rnd = Random();
    return String.fromCharCodes(Iterable.generate(
        length, (_) => chars.codeUnitAt(rnd.nextInt(chars.length))));
  }

  // ── VIEW ─────────────────────────────────────────────────────────────────
  Future<void> _logView() async {
    final currentUserId = supabase.auth.currentUser?.id;
    final location = await LocationService.forCurrentUser();
    try {
      await supabase.from('views').insert({
        'user_id': currentUserId,
        'item_id': _itemId,
        'item_table': _itemTable,
        // Also write item_uid so future queries can use uuid-only lookup
        if (_itemUid != null) 'item_uid': _itemUid,
        ...location.toInsertMap(), // country, state, pincode
      });
    } catch (e) {
      debugPrint('Error logging view: $e');
    }
  }

  // ── INITIALISE LIKE / UNLOCK STATE ───────────────────────────────────────
  Future<void> _initializeInteractionState() async {
    final uid = supabase.auth.currentUser?.id;

    try {
      // Prefer uid-based count (table-agnostic) when uid is available
      if (_itemUid != null) {
        _likeCount = await supabase
            .from('likes')
            .count(CountOption.exact)
            .eq('item_uid', _itemUid!);
      } else {
        _likeCount = await supabase
            .from('likes')
            .count(CountOption.exact)
            .match({'item_id': _itemId, 'item_table': _itemTable});
      }
    } catch (e) {
      debugPrint('Error getting like count: $e');
      _likeCount = 0;
    }

    if (uid != null) {
      try {
        final Map<String, Object> matchQuery = {'user_id': uid};
        if (_itemUid != null) {
          matchQuery['item_uid'] = _itemUid!;
        } else {
          matchQuery['item_id'] = _itemId;
          matchQuery['item_table'] = _itemTable;
        }
        final likeResponse = await supabase
            .from('likes')
            .select('id')
            .match(matchQuery)
            .maybeSingle();
        _userLiked = (likeResponse != null);
      } catch (e) {
        debugPrint('Error checking user like: $e');
        _userLiked = false;
      }
    }

    if (uid != null) {
      try {
        final unlockData = await supabase
            .from('quotes')
            .select('status, expires_at')
            .match({
              'user_id': uid,
              'product_id': widget.jewelryItem.id.toString(),
              'status': 'valid',
            })
            .order('expires_at', ascending: false)
            .limit(1)
            .maybeSingle();

        if (unlockData != null) {
          final expiresAtStr = unlockData['expires_at'] as String?;
          if (expiresAtStr != null) {
            final expiresAt = DateTime.tryParse(expiresAtStr);
            if (expiresAt != null && expiresAt.isAfter(DateTime.now())) {
              _detailsRevealed = true;
            }
          }
        }
      } catch (e) {
        debugPrint('Error checking for unlocked item details: $e');
      }
    }

    if (mounted) setState(() => _isLoadingInteraction = false);
  }

  // ── PIN (board entry) ────────────────────────────────────────────────────
  Future<String?> _ensurePinExists() async {
    if (_pinId != null) return _pinId;

    final uid = supabase.auth.currentUser?.id;
    if (uid == null) {
      showDialog(
        context: context,
        barrierDismissible: true,
        builder: (_) => const LoginRequiredDialog(),
      );
      return null;
    }

    _shareSlug ??= _generateRandomSlug(8);

    try {
      final newPin = await supabase
          .from('pins')
          .insert({
            'owner_id': uid,
            'title': widget.jewelryItem.productTitle,
            'image_url': widget.jewelryItem.image,
            'description': widget.jewelryItem.description,
            'share_slug': _shareSlug,
          })
          .select('id')
          .single();
      _pinId = newPin['id'];
      return _pinId;
    } catch (e) {
      debugPrint('Error creating pin on demand: $e');
      _shareSlug = null;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error creating interaction record: $e')),
        );
      }
      return null;
    }
  }

  // ── LIKE ─────────────────────────────────────────────────────────────────
  Future<void> _toggleLike() async {
    if (_isLiking || _isLoadingInteraction) return;

    final uid = supabase.auth.currentUser?.id;
    if (uid == null) {
      showDialog(
        context: context,
        barrierDismissible: true,
        builder: (_) => const LoginRequiredDialog(),
      );
      return;
    }

    setState(() => _isLiking = true);

    try {
      if (_userLiked) {
        // Unlike — no location needed for deletes
        await supabase.from('likes').delete().match({
          'user_id': uid,
          'item_id': _itemId,
          'item_table': _itemTable,
        });
        _likeCount--;
      } else {
        FirebaseAnalytics.instance.logEvent(
          name: 'like_item',
          parameters: {
            'item_id': _itemId,
            'item_name': widget.jewelryItem.productTitle,
            'content_type': 'jewelry',
          },
        );

        // Insert like WITH location
        final location = await LocationService.forCurrentUser();
        await supabase.from('likes').insert({
          'user_id': uid,
          'item_id': _itemId,
          'item_table': _itemTable,
          // Also write item_uid for table-agnostic future queries
          if (_itemUid != null) 'item_uid': _itemUid,
          ...location.toInsertMap(), // country, state, pincode
        });

        // Notify the product owner
        try {
          final response = await supabase
              .from(_itemTable)
              .select('user_id')
              .eq('id', _itemId)
              .maybeSingle();
          if (response != null &&
              response['user_id'] != null &&
              response['user_id'] != uid) {
            await supabase.from('notifications').insert({
              'user_id': response['user_id'],
              'type': 'engagement',
              'title': 'New Like',
              'body':
                  'Someone liked your product "${widget.jewelryItem.productTitle}".',
              'related_item_id': _itemId.toString(),
            });
          }
        } catch (e) {
          debugPrint('Notification insert error: $e');
        }

        _likeCount++;
      }
      if (mounted) setState(() => _userLiked = !_userLiked);
    } catch (e) {
      debugPrint('Error toggling like: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error updating like status: $e')),
        );
      }
      if (_userLiked) {
        _likeCount++;
      } else {
        _likeCount--;
      }
    } finally {
      if (mounted) setState(() => _isLiking = false);
    }
  }

  // ── SAVE TO BOARD ─────────────────────────────────────────────────────────
  Future<void> _saveToBoard() async {
    if (_isSaving || _isLoadingInteraction) return;

    final pinId = await _ensurePinExists();
    if (pinId == null) return;

    setState(() => _isSaving = true);

    // Fire-and-forget: log save event with location to public.saves
    unawaited(_logSaveEvent());

    if (!mounted) return;
    final boardsProvider = context.read<BoardsProvider>();
    await boardsProvider.fetchBoards();

    if (mounted) {
      showDialog(
        context: context,
        builder: (context) => SaveToBoardDialog(item: widget.jewelryItem),
      );
    }

    if (mounted) setState(() => _isSaving = false);
  }

  /// Logs a save event to public.saves with full location data.
  Future<void> _logSaveEvent() async {
    final uid = supabase.auth.currentUser?.id;
    if (uid == null) return;
    try {
      final location = await LocationService.forCurrentUser();
      await supabase.from('saves').insert({
        'user_id': uid,
        'item_id': _itemId,
        'item_table': _itemTable,
        // Also write item_uid for table-agnostic future queries
        if (_itemUid != null) 'item_uid': _itemUid,
        ...location.toInsertMap(), // country, state, pincode
      });
    } catch (e) {
      debugPrint('Error logging save event: $e');
    }
  }

  // ── IMAGE DOWNLOAD ────────────────────────────────────────────────────────
  Future<Uint8List> _downloadImageBytes(String imageUrl) async {
    final uri = Uri.parse(imageUrl);

    if (uri.path.contains('/storage/v1/')) {
      final pathSegments = uri.pathSegments;
      int bucketIndex = pathSegments.indexOf('public');
      if (bucketIndex == -1) bucketIndex = pathSegments.indexOf('object');

      if (bucketIndex != -1 && (bucketIndex + 1) < pathSegments.length) {
        final bucket = pathSegments[bucketIndex + 1];
        final path = pathSegments.sublist(bucketIndex + 2).join('/');

        if (bucket == 'designer-files') {
          try {
            return await supabase.storage.from(bucket).download(path);
          } catch (e) {
            debugPrint(
                'Supabase download failed: $e. Falling back to http.get');
          }
        }
      }
    }

    final response = await http.get(uri);
    if (response.statusCode == 200) return response.bodyBytes;
    throw Exception('Failed to download image: ${response.statusCode}');
  }

  Future<void> _shareItem() async {
    if (_isSharing || _isLoadingInteraction) return;

    setState(() {
      _isSharing = true;
    });

    try {
      await ShareUtils.shareJewelryItem(context, widget.jewelryItem, supabase);
    } finally {
      if (mounted) {
        setState(() {
          _isSharing = false;
        });
      }
    }
  }

  void _showQuotePopup(BuildContext context) {
    // Check if metal type is silver
    final metal = widget.jewelryItem.metalType?.toLowerCase() ?? '';
    final url = widget.jewelryItem.scrapedUrl ?? 'nourl';
    if (metal.startsWith('akd-')) {
      _launchSilverProductUrl(url);
      return;
    }

    final userProfileProvider =
        Provider.of<UserProfileProvider>(context, listen: false);
    final quoteService = Provider.of<QuoteService>(context, listen: false);
    final UserProfile? currentUser = userProfileProvider.userProfile;

    if (currentUser == null) {
      showDialog(
        context: context,
        barrierDismissible: true,
        builder: (_) => const LoginRequiredDialog(),
      );
      return;
    }

    showDialog(
      context: context,
      builder: (_) => QuoteRequestDialog(
        user: currentUser,
        product: widget.jewelryItem,
        quoteService: quoteService,
      ),
    );
  }

  Future<void> _launchSilverProductUrl(String websitelink) async {
    // Update this URL to your desired website
    if (websitelink == 'nourl') {
      debugPrint('Url doesnt exist');
    } else {
      try {
        final Uri url = Uri.parse(websitelink);
        if (await canLaunchUrl(url)) {
          await launchUrl(
            url,
            mode: LaunchMode.externalApplication,
          );
        } else {
          debugPrint('Could not launch $websitelink');
        }
      } catch (e) {
        debugPrint('Error launching URL: $e');
      }
    }
  }

  void _onGetDetailsPressed(BuildContext context) async {
    final profile = Provider.of<UserProfileProvider>(context, listen: false);

    // 1. If guest (not logged in), show Join Dialog
    if (profile.userProfile == null) {
      if (mounted) {
        showDialog(
          context: context,
          barrierDismissible: true,
          builder: (_) => const LoginRequiredDialog(),
        );
      }
      return;
    }

    if (profile.creditsRemaining <= 0) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
              content: Text(
                  'You are out of credits! Share your referral code to get more.')),
        );
      }
      return;
    }

    // Check if user has consumed 80% or more of their credits BEFORE proceeding
    bool shouldShowWarning = false;
    int creditsRemaining = profile.creditsRemaining;
    int creditsAllocated = 10; // default

    try {
      final uid = supabase.auth.currentUser?.id;
      if (uid != null) {
        // Fetch user's credit allocation info
        final userResponse = await supabase
            .from('users')
            .select('credits_remaining')
            .eq('id', uid)
            .maybeSingle();

        creditsRemaining = userResponse?['credits_remaining'] as int? ?? 0;

        // Get monthly credit allocation from settings
        final settingsResponse = await supabase
            .from('settings')
            .select('value')
            .eq('key', 'monthly_credits')
            .maybeSingle();

        creditsAllocated = settingsResponse != null
            ? int.tryParse(settingsResponse['value'] as String? ?? '10') ?? 10
            : 10;

        // Calculate percentage remaining
        final percentageRemaining = creditsAllocated > 0
            ? (creditsRemaining / creditsAllocated) * 100
            : 0.0;

        // Show warning if 80% or more has been consumed (20% or less remaining)
        shouldShowWarning = percentageRemaining <= 20;
      }
    } catch (e) {
      debugPrint('Error checking credit usage: $e');
      // Continue anyway if there's an error checking
    }

    // If 80%+ credits consumed, show warning popup BEFORE using credits
    if (shouldShowWarning && context.mounted) {
      final bool? proceedAnyway = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (context) => AlertDialog(
          title: const Text('⚠️ Low Credits Warning'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'You have used 80% or more of your allocated credits!',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
              const SizedBox(height: 16),
              Text(
                'Credits Remaining: $creditsRemaining / $creditsAllocated',
                style: const TextStyle(fontSize: 14),
              ),
              const SizedBox(height: 8),
              Text(
                'Percentage Used: ${creditsAllocated > 0 ? (((creditsAllocated - creditsRemaining) / creditsAllocated) * 100).toStringAsFixed(1) : '0.0'}%',
                style: const TextStyle(fontSize: 14),
              ),
              const SizedBox(height: 16),
              const Text(
                'Do you want to proceed and use a credit? Consider sharing your referral code to earn more credits!',
                style: TextStyle(fontSize: 13, color: Colors.grey),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () {
                Navigator.of(context).pop(false);
                context.push('/referral');
              },
              child: const Text('Share Referral Code'),
            ),
            ElevatedButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Use Credits'),
            ),
          ],
        ),
      );

      // If user cancels or dismisses, don't proceed
      if (proceedAnyway != true) {
        return;
      }
    }

    // Directly use the credit and reveal details (no intermediate popup)
    if (!context.mounted) return;
    await _useQuoteCredit(context);
  }

  Future<void> _useQuoteCredit(BuildContext context) async {
    final scaffoldMessenger = ScaffoldMessenger.of(context);
    final profile = Provider.of<UserProfileProvider>(context, listen: false);
    final uid = supabase.auth.currentUser?.id;

    if (uid == null) {
      showDialog(
        context: context,
        barrierDismissible: true,
        builder: (_) => const LoginRequiredDialog(),
      );
      return;
    }

    try {
      // --- SECURE: Use RPC to deduct credit and create quote on server ---
      final response = await supabase.rpc('redeem_quote_credit', params: {
        'p_product_id': widget.jewelryItem.id.toString(),
        'p_is_designer': widget.jewelryItem.isDesignerProduct,
      });

      // Update local state based on server response
      if (response != null && response['success'] == true) {
        int deductedAmount = response['deducted_amount'] ?? 1;
        int creditsRemaining = response['credits_remaining'] ?? 0;
        int creditsAllocated =
            response['credits_allocated'] ?? creditsRemaining + deductedAmount;

        if (response['credits_remaining'] != null) {
          profile.syncCredits(creditsRemaining);
        } else {
          profile.deductCredits(deductedAmount);
        }

        await FirebaseAnalytics.instance.logSpendVirtualCurrency(
          itemName: 'reveal_details', // What they bought
          virtualCurrencyName: 'credits', // Currency type
          value: deductedAmount, // Amount spent
        );

        // Optional: Track specifically as a "lead" generation
        await FirebaseAnalytics.instance.logEvent(
          name: 'get_quote_unlocked',
          parameters: {
            'item_id': widget.jewelryItem.id,
            'item_name': widget.jewelryItem.productTitle,
          },
        );

        // Check if 80% of credits have been consumed (20% or less remaining)
        final percentageRemaining = (creditsRemaining / creditsAllocated) * 100;
        if (percentageRemaining <= 20 && mounted) {
          _showCreditUsageWarning(creditsRemaining, creditsAllocated);
        }

        if (mounted) {
          // Refetch full product details with all columns
          // Pass isDesignerProduct flag to ensure we query the correct table
          final fullProduct = await _jewelryService.getJewelryItem(
            _itemId,
            isDesignerProduct: widget.jewelryItem.isDesignerProduct,
            isManufacturerProduct: widget.jewelryItem.isManufacturerProduct,
          );

          setState(() {
            _detailsRevealed = true;
            if (fullProduct != null) {
              _fullProductDetails = fullProduct;
              // Update image URLs if new images are available
              if (fullProduct.images != null &&
                  fullProduct.images!.isNotEmpty) {
                _imageUrls = fullProduct.images!;
              }
            }
            // Refetch similar items after revealing details to get more results
            _similarItemsFuture = _jewelryService.fetchSimilarItems(
              currentItemId: _itemId,
              metalType: _fullProductDetails?.metalType ??
                  widget.jewelryItem.metalType,
              productType: _fullProductDetails?.productType ??
                  widget.jewelryItem.productType,
              category:
                  _fullProductDetails?.category ?? widget.jewelryItem.category,
              subCategory: _fullProductDetails?.subCategory ??
                  widget.jewelryItem.subCategory,
              categories:
                  _categoriesOf(_fullProductDetails ?? widget.jewelryItem),
              limit: 80,
              isDesigner: widget.jewelryItem.isDesignerProduct,
              isManufacturer: widget.jewelryItem.isManufacturerProduct,
            );
          });
          scaffoldMessenger.showSnackBar(
            SnackBar(
              content: Text(
                  'Details revealed! $deductedAmount credit${deductedAmount > 1 ? 's' : ''} used.'),
              backgroundColor: Colors.green,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('Error using quote credit: $e');
      if (mounted) {
        scaffoldMessenger.showSnackBar(
          SnackBar(
            content: Text(
                'Could not get details. Please try again. Error: ${e is PostgrestException ? e.message : e.toString()}'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  void _showCreditUsageWarning(int creditsRemaining, int creditsAllocated) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('Credit Usage Alert'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'You have used 80% of your allocated credits!',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
            ),
            const SizedBox(height: 16),
            Text(
              'Credits Remaining: $creditsRemaining / $creditsAllocated',
              style: const TextStyle(fontSize: 14),
            ),
            const SizedBox(height: 8),
            Text(
              'Percentage Used: ${(((creditsAllocated - creditsRemaining) / creditsAllocated) * 100).toStringAsFixed(1)}%',
              style: const TextStyle(fontSize: 14),
            ),
            const SizedBox(height: 16),
            const Text(
              'Share your referral code to earn more credits and continue exploring!',
              style: TextStyle(fontSize: 13, color: Colors.grey),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
          ElevatedButton(
            onPressed: () {
              Navigator.of(context).pop();
              // Navigate to referral screen or share referral code
              context.push('/referral');
            },
            child: const Text('Share Referral Code'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: true,
      onPopInvokedWithResult: (didPop, result) async {
        if (didPop && _detailsRevealed) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                  'Product details saved to "View Detail History" on your profile.'),
              duration: Duration(seconds: 3),
            ),
          );
        }
      },
      child: Scaffold(
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final bool isWide = constraints.maxWidth > 800;
              return _buildPinterestLayout(context, isWide: isWide);
            },
          ),
        ),
      ),
    );
  }

  Widget _buildPinterestLayout(BuildContext context, {required bool isWide}) {
    final screenHeight = MediaQuery.sizeOf(context).height;
    // Image fills almost the top viewport (matching the 150% zoom look natively)
    final double imageHeight = isWide
        ? (screenHeight * 0.72).clamp(520.0, 680.0)
        : (screenHeight * 0.54).clamp(380.0, 560.0);

    return CustomScrollView(
      slivers: [
        // 1. PIN CARD (2-COLUMN CENTERED ON DESKTOP, STACKED ON MOBILE)
        SliverToBoxAdapter(
          child: isWide
              ? _buildWidePinterestCard(context, imageHeight)
              : _buildMobilePinterestCard(context, imageHeight),
        ),

        // 2. MORE LIKE THIS HEADING
        SliverToBoxAdapter(
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: isWide ? 1320 : double.infinity,
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24.0, 32.0, 24.0, 16.0),
                child: SizedBox(
                  width: double.infinity,
                  child: Text(
                    "More like this",
                    textAlign: isWide ? TextAlign.center : TextAlign.start,
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.bold,
                          fontSize: 24,
                          color: B2BColors.ink,
                        ),
                  ),
                ),
              ),
            ),
          ),
        ),

        // 3. MORE LIKE THIS IMAGES GRID STARTING BELOW
        SliverToBoxAdapter(
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: isWide ? 1320 : double.infinity,
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16.0),
                child: _buildSimilarItemsGrid(isSliver: false),
              ),
            ),
          ),
        ),

        const SliverToBoxAdapter(
          child: SizedBox(height: 56),
        ),
      ],
    );
  }

  Widget _buildWidePinterestCard(BuildContext context, double imageHeight) {
    final item = _fullProductDetails ?? widget.jewelryItem;
    final bool showFullDetails = _detailsRevealed;
    final bool showTitle = _detailsRevealed;

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: 1320,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20.0, vertical: 16.0),
          child: Container(
            width: double.infinity,
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(32),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.06),
                  blurRadius: 24,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            clipBehavior: Clip.antiAlias,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // LEFT: IMAGE COLUMN (Takes ~50% of the card)
                Expanded(
                  flex: 5,
                  child: Container(
                    color: Theme.of(context).cardColor,
                    padding: const EdgeInsets.all(20.0),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        SizedBox(
                          height: imageHeight,
                          child: _buildHeroImage(context, isWide: true),
                        ),
                        if (_imageUrls.length > 1)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 12.0),
                            child: _buildImageThumbnails(),
                          ),
                      ],
                    ),
                  ),
                ),

                // Vertical divider
                Container(
                  width: 1,
                  height: imageHeight,
                  color: const Color(0xFFF0F0F0),
                ),

                // RIGHT: DETAILS COLUMN (Takes ~50% of the card)
                Expanded(
                  flex: 5,
                  child: Padding(
                    padding: const EdgeInsets.all(36.0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Top bar: Like + count, Info, Share, Save (Bookmark), and Red Save Button
                        _buildTopActionBar(isWide: true),
                        const SizedBox(height: 24),

                        // Title
                        Text(
                          showTitle ? item.productTitle : "Jewellery Design",
                          style: Theme.of(context)
                              .textTheme
                              .headlineMedium
                              ?.copyWith(
                                fontWeight: FontWeight.bold,
                                fontSize: 28,
                                color: B2BColors.ink,
                              ),
                        ),

                        // Price
                        if (item.price != null) ...[
                          const SizedBox(height: 8),
                          Text(
                            '₹${item.price}',
                            style: const TextStyle(
                              fontSize: 22,
                              fontWeight: FontWeight.bold,
                              color: B2BColors.primary,
                            ),
                          ),
                        ],

                        const SizedBox(height: 24),

                        // Prominent CTA Button (like "Visit site" in Pinterest)
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton(
                            onPressed: _detailsRevealed
                                ? () => _showQuotePopup(context)
                                : () => _onGetDetailsPressed(context),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: B2BColors.primary,
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(vertical: 16),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(28),
                              ),
                              elevation: 0,
                            ),
                            child: Text(
                              _detailsRevealed
                                  ? _ctaButtonText
                                  : (_isInstantProduct
                                      ? 'Know price'
                                      : 'Get Details'),
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 16,
                              ),
                            ),
                          ),
                        ),

                        const SizedBox(height: 24),

                        // Jewelry Details Section Open There!
                        _buildJewelryDetailsSection(
                            context, item, showFullDetails),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildMobilePinterestCard(BuildContext context, double imageHeight) {
    final item = _fullProductDetails ?? widget.jewelryItem;
    final bool showFullDetails = _detailsRevealed;
    final bool showTitle = _detailsRevealed;

    return Container(
      color: Colors.white,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Hero Image taking >50% of screen height
          SizedBox(
            height: imageHeight,
            child: _buildHeroImage(context, isWide: false),
          ),
          Padding(
            padding: const EdgeInsets.all(16.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildTopActionBar(isWide: false),
                const SizedBox(height: 12),
                Text(
                  showTitle ? item.productTitle : "Jewellery Design",
                  style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                        color: B2BColors.ink,
                      ),
                ),
                if (item.price != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    '₹${item.price}',
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                      color: B2BColors.primary,
                    ),
                  ),
                ],
                if (_imageUrls.length > 1) ...[
                  const SizedBox(height: 12),
                  _buildImageThumbnails(),
                ],
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: _detailsRevealed
                        ? () => _showQuotePopup(context)
                        : () => _onGetDetailsPressed(context),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: B2BColors.primary,
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(28),
                      ),
                      elevation: 0,
                    ),
                    child: Text(
                      _detailsRevealed
                          ? _ctaButtonText
                          : (_isInstantProduct ? 'Know price' : 'Get Details'),
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 15,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                _buildJewelryDetailsSection(
                    context, item, showFullDetails),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTopActionBar({required bool isWide}) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        // Left Action Icons
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 1. Like with count
            InkWell(
              onTap: _isLiking ? null : _toggleLike,
              borderRadius: BorderRadius.circular(20),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_isLiking)
                      const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    else
                      Icon(
                        _userLiked ? Icons.favorite : Icons.favorite_border,
                        color: _userLiked ? Colors.red : Colors.black87,
                        size: 22,
                      ),
                    if (_likeCount > 0) ...[
                      const SizedBox(width: 4),
                      Text(
                        '$_likeCount',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(width: 4),

            // 2. Info icon (in place of comment icon)
            IconButton(
              icon: const Icon(Icons.info_outline, size: 22),
              onPressed: () {
                // Focus / info
              },
              tooltip: 'Jewelry Details',
            ),
            const SizedBox(width: 4),

            // 3. Share icon
            IconButton(
              icon: _isSharing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.share_outlined, size: 22),
              onPressed: _isSharing ? null : _shareItem,
              tooltip: 'Share',
            ),
            const SizedBox(width: 4),

            // 4. Save to board icon (bookmark)
            IconButton(
              icon: _isSaving
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.bookmark_add_outlined, size: 22),
              onPressed: _isSaving ? null : _saveToBoard,
              tooltip: 'Save to Board',
            ),
          ],
        ),

        // Right: Red Save Button (Pinterest red)
      //   ElevatedButton(
      //     onPressed: _isSaving ? null : _saveToBoard,
      //     style: ElevatedButton.styleFrom(
      //       backgroundColor: const Color(0xFFE60023),
      //       foregroundColor: Colors.white,
      //       padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      //       shape: RoundedRectangleBorder(
      //         borderRadius: BorderRadius.circular(24),
      //       ),
      //       elevation: 0,
      //     ),
      //     child: _isSaving
      //         ? const SizedBox(
      //             width: 16,
      //             height: 16,
      //             child: CircularProgressIndicator(
      //               strokeWidth: 2,
      //               valueColor: AlwaysStoppedAnimation<Color>(Colors.white),
      //             ),
      //           )
      //         : const Text(
      //             'Save',
      //             style: TextStyle(
      //               fontWeight: FontWeight.bold,
      //               fontSize: 14,
      //             ),
      //           ),
      //   ),
      ],
    );
  }

  List<Widget> _buildRequestedCatalogRows(JewelryItem item) {
    const fields = <String, String>{
      'Product Title': 'Product Title:',
      'Description': 'Description:',
      'Product Type': 'Product Type:',
      'Gender': 'Gender:',
      'Plating': 'Plating:',
      'Enamel Work': 'Enamel Work:',
      'Customizable': 'Customizable:',
      'Plain': 'Plain:',
      'Studded': 'Studded:',
    };
    return [
      for (final entry in fields.entries)
        if (_formatCatalogValue(item.rawProductData[entry.key]).isNotEmpty)
          _buildDetailRow(
              entry.value, _formatCatalogValue(item.rawProductData[entry.key])),
    ];
  }

  String _formatCatalogValue(dynamic value) {
    if (value == null) return '';
    final values = value is Iterable ? value : [value];
    return values
        .map((part) => part.toString().trim())
        .where((part) => part.isNotEmpty && part.toLowerCase() != 'null')
        .join(', ');
  }

  Widget _buildJewelryDetailsSection(
      BuildContext context, JewelryItem item, bool showFullDetails) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFF9F9F9),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFEEEEEE)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.info_outline, size: 20, color: B2BColors.primary),
              const SizedBox(width: 8),
              Text(
                "Jewelry Details",
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: B2BColors.ink,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Divider(height: 1, color: Color(0xFFEAEAEA)),
          const SizedBox(height: 12),
          if (showFullDetails) ...[
            if (widget.showFullCatalogDetails)
              ..._buildRequestedCatalogRows(item),
            if (item.metalPurity != null && item.metalPurity!.isNotEmpty)
              _buildDetailRow("Metal Purity:", item.metalPurity!),
            if (item.goldWeight != null && item.goldWeight!.isNotEmpty)
              _buildDetailRow("Metal Weight:", item.goldWeight!),
            if (item.metalWeight != null && item.metalWeight!.isNotEmpty)
              _buildDetailRow("Metal Weight:", item.metalWeight!),
            if (item.metalColor != null && item.metalColor!.isNotEmpty)
              _buildDetailRow("Metal Color:", item.metalColor!),
            if (item.metalFinish != null && item.metalFinish!.isNotEmpty)
              _buildDetailRow("Metal Finish:", item.metalFinish!),
            if (item.metalType != null && item.metalType!.isNotEmpty)
              _buildDetailRow("Metal Type:", item.metalType!),
            ...(() {
              if (item.stoneType != null) {
                final stoneTypeValue = _filterAndJoinList(item.stoneType);
                if (stoneTypeValue.isNotEmpty) {
                  return [_buildDetailRow("Stone Type:", stoneTypeValue)];
                }
              }
              return <Widget>[];
            })(),
            ...(() {
              if (item.stoneColor != null) {
                final stoneColorValue = _filterAndJoinList(item.stoneColor);
                if (stoneColorValue.isNotEmpty) {
                  return [_buildDetailRow("Stone Color:", stoneColorValue)];
                }
              }
              return <Widget>[];
            })(),
            ...(() {
              if (item.stoneCount != null) {
                final stoneCountValue = _filterAndJoinList(item.stoneCount);
                if (stoneCountValue.isNotEmpty) {
                  return [_buildDetailRow("Stone Count:", stoneCountValue)];
                }
              }
              return <Widget>[];
            })(),
            ...(() {
              if (item.stonePurity != null) {
                final stonePurityValue = _filterAndJoinList(item.stonePurity);
                if (stonePurityValue.isNotEmpty) {
                  return [_buildDetailRow("Stone Purity:", stonePurityValue)];
                }
              }
              return <Widget>[];
            })(),
            ...(() {
              if (item.stoneQuality != null) {
                final stoneQualityValue = _filterAndJoinList(item.stoneQuality);
                if (stoneQualityValue.isNotEmpty) {
                  return [_buildDetailRow("Stone Quality:", stoneQualityValue)];
                }
              }
              return <Widget>[];
            })(),
            ...(() {
              if (item.stoneCut != null) {
                final stoneCutValue = _filterAndJoinList(item.stoneCut);
                if (stoneCutValue.isNotEmpty) {
                  return [_buildDetailRow("Stone Cut:", stoneCutValue)];
                }
              }
              return <Widget>[];
            })(),
            ...(() {
              if (item.stoneUsed != null) {
                final stoneUsedValue = _filterAndJoinList(item.stoneUsed);
                if (stoneUsedValue.isNotEmpty) {
                  return [_buildDetailRow("Stone Used:", stoneUsedValue)];
                }
              }
              return <Widget>[];
            })(),
            ...(() {
              if (item.stoneWeight != null) {
                final stoneWeightValue = _filterAndJoinList(item.stoneWeight);
                if (stoneWeightValue.isNotEmpty) {
                  return [_buildDetailRow("Stone Weight:", stoneWeightValue)];
                }
              }
              return <Widget>[];
            })(),
            ...(() {
              if (item.stoneSetting != null) {
                final stoneSettingValue = _filterAndJoinList(item.stoneSetting);
                if (stoneSettingValue.isNotEmpty) {
                  return [
                    _buildDetailRow("Stone Settings:", stoneSettingValue)
                  ];
                }
              }
              return <Widget>[];
            })(),
          ] else ...[
            Text(
              'Unlock detailed product specifications by using a credit.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: B2BColors.inkSoft,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildHeroImage(BuildContext context, {required bool isWide}) {
    return Consumer<UserProfileProvider>(
      builder: (context, userProfile, child) {
        final bool isLocked = _donorImageLockEnabled &&
            !userProfile.isMember &&
            _selectedImageIndex > 0;

        return ClipRRect(
          borderRadius: BorderRadius.circular(isWide ? 32 : 0),
          child: Stack(
            fit: StackFit.expand,
            alignment: Alignment.center,
            children: [
              PageView.builder(
                controller: _pageController,
                itemCount: _imageUrls.length,
                onPageChanged: (index) {
                  setState(() {
                    _selectedImageIndex = index;
                    if (index < _thumbnailStartIndex) {
                      _thumbnailStartIndex = index;
                    } else if (index >= _thumbnailStartIndex + 3) {
                      _thumbnailStartIndex = index - 2;
                    }
                  });
                },
                itemBuilder: (context, index) {
                  final bool isImageLocked = _donorImageLockEnabled &&
                      !userProfile.isMember &&
                      index > 0;

                  return InteractiveViewer(
                    minScale: 1.0,
                    maxScale: isImageLocked ? 1.0 : 4.0,
                    child: Center(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(isWide ? 24 : 0),
                        child: ImageFiltered(
                          imageFilter: ImageFilter.blur(
                            sigmaX: isImageLocked ? 10.0 : 0.0,
                            sigmaY: isImageLocked ? 10.0 : 0.0,
                          ),
                          child: CachedNetworkImage(
                            imageUrl: _imageUrls[index],
                            fit: BoxFit.contain,
                            memCacheWidth: 1200,
                            errorWidget: (_, __, ___) => const Center(
                              child: Icon(Icons.broken_image, size: 48),
                            ),
                            placeholder: (context, url) =>
                                createBlurUpPlaceholder(),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),

              if (isLocked)
                Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 12),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.6),
                      borderRadius: BorderRadius.circular(30),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.lock, color: Colors.white),
                        SizedBox(width: 8),
                        Text(
                          "Donors Only",
                          style: TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),

              // Back button on top-left (White circle matching Pinterest)
              Positioned(
                top: 16,
                left: 16,
                child: Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.15),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: IconButton(
                    icon: const Icon(Icons.arrow_back, color: Colors.black87),
                    onPressed: () => Navigator.of(context).pop(),
                    tooltip: 'Back',
                  ),
                ),
              ),

              // Magnifying / zoom button on bottom-right (Interactive)
              Positioned(
                bottom: 16,
                right: 16,
                child: Material(
                  color: Colors.white.withValues(alpha: 0.95),
                  shape: const CircleBorder(),
                  elevation: 3,
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: () => _openFullScreenImageZoom(
                        context, _selectedImageIndex),
                    child: const Tooltip(
                      message: 'Magnify / Zoom',
                      child: Padding(
                        padding: EdgeInsets.all(10),
                        child: Icon(Icons.zoom_in,
                            size: 22, color: Colors.black87),
                      ),
                    ),
                  ),
                ),
              ),

              // Navigation arrows if multiple images
              if (_imageUrls.length > 1) ...[
                Positioned(
                  left: 16,
                  child: IconButton(
                    onPressed: _selectedImageIndex > 0
                        ? () {
                            _pageController.previousPage(
                              duration: const Duration(milliseconds: 300),
                              curve: Curves.easeInOut,
                            );
                          }
                        : null,
                    icon: const Icon(Icons.arrow_back_ios_new,
                        color: Colors.black87, size: 18),
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.white.withValues(alpha: 0.9),
                      padding: const EdgeInsets.all(10),
                      elevation: 2,
                    ),
                  ),
                ),
                Positioned(
                  right: 16,
                  child: IconButton(
                    onPressed: _selectedImageIndex < _imageUrls.length - 1
                        ? () {
                            _pageController.nextPage(
                              duration: const Duration(milliseconds: 300),
                              curve: Curves.easeInOut,
                            );
                          }
                        : null,
                    icon: const Icon(Icons.arrow_forward_ios,
                        color: Colors.black87, size: 18),
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.white.withValues(alpha: 0.9),
                      padding: const EdgeInsets.all(10),
                      elevation: 2,
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  void _openFullScreenImageZoom(BuildContext context, int initialIndex) {
    showDialog(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.94),
      builder: (dialogContext) {
        int currentIndex = initialIndex;
        final pageController = PageController(initialPage: initialIndex);

        return StatefulBuilder(
          builder: (context, setDialogState) {
            return Scaffold(
              backgroundColor: Colors.transparent,
              body: Stack(
                fit: StackFit.expand,
                children: [
                  // Fullscreen Zoomable Image Pager
                  PageView.builder(
                    controller: pageController,
                    itemCount: _imageUrls.length,
                    onPageChanged: (index) {
                      setDialogState(() => currentIndex = index);
                      setState(() => _selectedImageIndex = index);
                    },
                    itemBuilder: (context, index) {
                      return Center(
                        child: InteractiveViewer(
                          minScale: 1.0,
                          maxScale: 6.0,
                          clipBehavior: Clip.none,
                          child: CachedNetworkImage(
                            imageUrl: _imageUrls[index],
                            fit: BoxFit.contain,
                            memCacheWidth: 1600,
                            placeholder: (context, url) =>
                                createBlurUpPlaceholder(),
                            errorWidget: (_, __, ___) => const Center(
                              child: Icon(Icons.broken_image,
                                  size: 64, color: Colors.white70),
                            ),
                          ),
                        ),
                      );
                    },
                  ),

                  // Top Action Bar with Counter and Close Button
                  Positioned(
                    top: 20,
                    left: 20,
                    right: 20,
                    child: SafeArea(
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          if (_imageUrls.length > 1)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 8),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.6),
                                borderRadius: BorderRadius.circular(24),
                              ),
                              child: Text(
                                '${currentIndex + 1} / ${_imageUrls.length}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14,
                                ),
                              ),
                            )
                          else
                            const SizedBox.shrink(),
                          IconButton(
                            icon: const Icon(Icons.close,
                                color: Colors.white, size: 28),
                            style: IconButton.styleFrom(
                              backgroundColor:
                                  Colors.black.withValues(alpha: 0.6),
                              padding: const EdgeInsets.all(10),
                            ),
                            onPressed: () => Navigator.of(dialogContext).pop(),
                            tooltip: 'Close Zoom',
                          ),
                        ],
                      ),
                    ),
                  ),

                  // Navigation Arrows
                  if (_imageUrls.length > 1) ...[
                    if (currentIndex > 0)
                      Positioned(
                        left: 20,
                        top: 0,
                        bottom: 0,
                        child: Center(
                          child: IconButton(
                            icon: const Icon(Icons.arrow_back_ios_new,
                                color: Colors.white, size: 24),
                            style: IconButton.styleFrom(
                              backgroundColor:
                                  Colors.black.withValues(alpha: 0.5),
                              padding: const EdgeInsets.all(12),
                            ),
                            onPressed: () {
                              pageController.previousPage(
                                duration: const Duration(milliseconds: 300),
                                curve: Curves.easeInOut,
                              );
                            },
                          ),
                        ),
                      ),
                    if (currentIndex < _imageUrls.length - 1)
                      Positioned(
                        right: 20,
                        top: 0,
                        bottom: 0,
                        child: Center(
                          child: IconButton(
                            icon: const Icon(Icons.arrow_forward_ios,
                                color: Colors.white, size: 24),
                            style: IconButton.styleFrom(
                              backgroundColor:
                                  Colors.black.withValues(alpha: 0.5),
                              padding: const EdgeInsets.all(12),
                            ),
                            onPressed: () {
                              pageController.nextPage(
                                duration: const Duration(milliseconds: 300),
                                curve: Curves.easeInOut,
                              );
                            },
                          ),
                        ),
                      ),
                  ],
                ],
              ),
            );
          },
        );
      },
    );
  }

  // Helper function to filter out null/empty values from lists
  String _filterAndJoinList(List<String>? list) {
    if (list == null || list.isEmpty) return '';
    final filtered = list.where((s) {
      final trimmed = s.trim();
      return trimmed.isNotEmpty &&
          trimmed.toLowerCase() != 'null' &&
          trimmed.toLowerCase() != 'none' &&
          trimmed.toLowerCase() != 'n/a' &&
          trimmed.toLowerCase() != 'na';
    }).toList();
    return filtered.join(', ');
  }

  Widget _buildDetailRow(String title, String value) {
    final trimmedValue = value.trim();
    // Don't display if value is empty, null, "null", "none", "n/a", or "na"
    if (trimmedValue.isEmpty ||
        trimmedValue.toLowerCase() == 'null' ||
        trimmedValue.toLowerCase() == 'none' ||
        trimmedValue.toLowerCase() == 'n/a' ||
        trimmedValue.toLowerCase() == 'na') {
      return const SizedBox.shrink();
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4.0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(width: 8),
          Expanded(child: Text(value)),
        ],
      ),
    );
  }

  Widget _buildImageThumbnails() {
    // Only a single image → nothing to page through.
    if (_imageUrls.length <= 1) return const SizedBox.shrink();

    // Calculate visible thumbnails (max 3 at a time)
    final visibleCount = _imageUrls.length > 3 ? 3 : _imageUrls.length;
    final maxStartIndex = _imageUrls.length - visibleCount;

    return SizedBox(
      height: 60,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Left Arrow
          if (_imageUrls.length > 3)
            IconButton(
              icon: const Icon(Icons.arrow_back_ios, size: 16),
              padding: const EdgeInsets.all(4),
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              onPressed: _thumbnailStartIndex > 0
                  ? () {
                      setState(() {
                        _thumbnailStartIndex =
                            (_thumbnailStartIndex - 3).clamp(0, maxStartIndex);
                      });
                    }
                  : null,
              style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            )
          else
            const SizedBox(width: 0),

          // Thumbnails (show only 3)
          ...List.generate(visibleCount, (i) {
            final index = _thumbnailStartIndex + i;
            final isSelected = index == _selectedImageIndex;

            return GestureDetector(
              onTap: () {
                setState(() {
                  _selectedImageIndex = index;
                });
                _pageController.animateToPage(
                  index,
                  duration: const Duration(milliseconds: 300),
                  curve: Curves.easeInOut,
                );
              },
              child: Container(
                width: 60,
                height: 60,
                margin: const EdgeInsets.symmetric(horizontal: 4),
                decoration: BoxDecoration(
                  border: Border.all(
                    color: isSelected
                        ? Theme.of(context).primaryColor
                        : Colors.grey,
                    width: isSelected ? 3 : 1,
                  ),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: CachedNetworkImage(
                    imageUrl: _imageUrls[index],
                    fit: BoxFit.cover,
                    errorWidget: (_, __, ___) =>
                        const Icon(Icons.broken_image, size: 20),
                    placeholder: (context, url) => createBlurUpPlaceholder(),
                  ),
                ),
              ),
            );
          }),

          // Right Arrow
          if (_imageUrls.length > 3)
            IconButton(
              icon: const Icon(Icons.arrow_forward_ios, size: 16),
              padding: const EdgeInsets.all(4),
              constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              onPressed: _thumbnailStartIndex < maxStartIndex
                  ? () {
                      setState(() {
                        _thumbnailStartIndex =
                            (_thumbnailStartIndex + 3).clamp(0, maxStartIndex);
                      });
                    }
                  : null,
              style: IconButton.styleFrom(
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            )
          else
            const SizedBox(width: 0),
        ],
      ),
    );
  }

  Widget _buildSimilarItemsGrid({bool isSliver = false}) {
    return FutureBuilder<List<JewelryItem>>(
      future: _similarItemsFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return isSliver
              ? const SliverFillRemaining(
                  child: Center(child: CircularProgressIndicator()))
              : const Center(child: CircularProgressIndicator());
        }
        if (snapshot.hasError) {
          final errorText = 'Error loading similar items: ${snapshot.error}';
          debugPrint(errorText);
          return isSliver
              ? SliverToBoxAdapter(child: Center(child: Text(errorText)))
              : Center(child: Text(errorText));
        }
        if (!snapshot.hasData || snapshot.data!.isEmpty) {
          return isSliver
              ? const SliverToBoxAdapter(child: SizedBox.shrink())
              : const SizedBox.shrink();
        }

        final items = snapshot.data!;
        final screenWidth = MediaQuery.sizeOf(context).width;
        final int columnCount = screenWidth > 800
            ? (screenWidth / 250).floor().clamp(4, 5)
            : (screenWidth / 170).floor().clamp(2, 3);
        Widget gridWidget = MasonryGridView.count(
          physics: const NeverScrollableScrollPhysics(),
          shrinkWrap: true,
          crossAxisCount: columnCount,
          mainAxisSpacing: 16,
          crossAxisSpacing: 16,
          padding: const EdgeInsets.symmetric(horizontal: 16.0),
          itemCount: items.length,
          itemBuilder: (context, index) {
            final item = items[index];
            return GestureDetector(
              onTap: () {
                openProduct(context, item, from: items);
              },
              child: Card(
                elevation: 0,
                color: Colors.white,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                  side: const BorderSide(color: B2BColors.border),
                ),
                clipBehavior: Clip.antiAlias,
                child: AspectRatio(
                  aspectRatio: item.aspectRatio,
                  child: _similarItemImage(item.image),
                ),
              ),
            );
          },
        );

        // If used as a sliver, wrap the non-sliver GridView in a SliverToBoxAdapter
        if (isSliver) {
          return SliverPadding(
              padding: const EdgeInsets.all(8.0),
              sliver: SliverToBoxAdapter(child: SizedBox(child: gridWidget)));
        } else {
          // Add padding when not a sliver (for tab view)
          return Padding(padding: const EdgeInsets.all(8.0), child: gridWidget);
        }
      },
    );
  }

  // Helper to safely render a similar-item image (handles null/empty URLs)
  Widget _similarItemImage(String? url) {
    if (url == null || url.isEmpty) {
      return Container(
        color: Colors.grey[200],
        child: const Center(child: Icon(Icons.broken_image)),
      );
    }

    return CachedNetworkImage(
      imageUrl: url,
      fit: BoxFit.cover,
      memCacheWidth: 400,
      errorWidget: (_, __, ___) => Container(
          color: Colors.grey[200], child: const Icon(Icons.broken_image)),
      placeholder: (context, url) => createBlurUpPlaceholder(),
    );
  }
}
