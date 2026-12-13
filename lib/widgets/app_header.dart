import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

class AppHeader extends StatelessWidget {
  const AppHeader({
    super.key,
    required this.subtitle,
    required this.isOnline,
    this.onToggleOnline,
    this.pendingQueueCount = 0,
    this.onQueueTap,
  });

  final String subtitle;
  final bool isOnline;
  final VoidCallback? onToggleOnline;
  final int pendingQueueCount;
  final VoidCallback? onQueueTap;

  @override
  Widget build(BuildContext context) {
    final top = MediaQuery.of(context).padding.top;

    final pillBg = isOnline
        ? const Color(0xFF1E40AF).withValues(alpha: 0.5)
        : AppColors.accent.withValues(alpha: 0.2);
    final pillBorder = isOnline
        ? const Color(0xFF60A5FA)
        : const Color(0xFFFB923C).withValues(alpha: 0.5);
    final pillText = isOnline
        ? const Color(0xFFDBEAFE)
        : const Color(0xFFFFEDD5);

    return Container(
      padding: EdgeInsets.fromLTRB(20, top + 16, 20, 20),
      decoration: BoxDecoration(
        color: AppColors.primary,
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(24)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.12),
            blurRadius: 8,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'ASPAL',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 24,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.3,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Color(0xFFBFDBFE),
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (pendingQueueCount > 0) ...[
                GestureDetector(
                  key: const Key('header-queue-pill'),
                  onTap: onQueueTap,
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: AppColors.accent.withValues(alpha: 0.28),
                      border: Border.all(
                        color: const Color(0xFFFDBA74).withValues(alpha: 0.7),
                      ),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.cloud_upload_outlined,
                          size: 13,
                          color: Color(0xFFFFEDD5),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '$pendingQueueCount',
                          style: const TextStyle(
                            color: Color(0xFFFFEDD5),
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              GestureDetector(
                key: const Key('header-connectivity-pill'),
                onTap: onToggleOnline,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: pillBg,
                    border: Border.all(color: pillBorder),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        isOnline ? Icons.wifi : Icons.wifi_off,
                        size: 14,
                        color: pillText,
                      ),
                      const SizedBox(width: 6),
                      Text(
                        isOnline ? 'Online' : 'Offline',
                        style: TextStyle(
                          color: pillText,
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
