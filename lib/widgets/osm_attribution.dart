import 'package:flutter/material.dart';

import '../app/theme.dart';
import 'osm_tile_provider.dart';

/// The OpenStreetMap licence attribution the tile policy requires: always visible, in a bottom corner of the map,
/// never behind a toggle.
class OsmAttribution extends StatelessWidget {
  const OsmAttribution({super.key});

  @override
  Widget build(BuildContext context) => const SafeArea(
        child: Align(
          alignment: Alignment.bottomRight,
          child: DecoratedBox(
            decoration: BoxDecoration(color: Color(0xCC121212)),
            child: Padding(
              padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Text(
                osmAttribution,
                textDirection: TextDirection.ltr,
                style: TextStyle(fontSize: 11, color: AppColors.textPrimary),
              ),
            ),
          ),
        ),
      );
}
