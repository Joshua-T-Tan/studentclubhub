-- ============================================================
-- upload_limit_2026_11.sql (migration: business_media_10mb)
-- Business photos/videos are capped at 10 MB per file (was 50 MB) by the
-- storage bucket itself, so one popular video can't use up the free plan's
-- 5 GB/month download (egress) allowance. Raise it again after upgrading.
-- ============================================================
update storage.buckets set file_size_limit = 10485760 where id = 'business-media';
