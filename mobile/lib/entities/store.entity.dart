import 'package:immich_mobile/domain/services/store.service.dart';

// A pooled sync isolate can serve more than one task. Each task disposes
// StoreService and clears its cache. A top-level final would pin the first,
// empty instance after re-initialization and lose the current user/endpoint.
// ignore: non_constant_identifier_names
StoreService get Store => StoreService.I;
