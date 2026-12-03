-- Phase A: 10 queries × 20 rows (stable order by feature_id). Run in DataGrip map per tab.

-- 1) buffer
SELECT method, feature_id, cd_mun, sigla_uf, n_points, geom
FROM geo_sample.features
WHERE method = 'buffer'
ORDER BY feature_id
LIMIT 20;

-- 2) corridor
SELECT method, feature_id, cd_mun, sigla_uf, n_points, geom
FROM geo_sample.features
WHERE method = 'corridor'
ORDER BY feature_id
LIMIT 20;

-- 3) convex_hull
SELECT method, feature_id, cd_mun, sigla_uf, n_points, geom
FROM geo_sample.features
WHERE method = 'convex_hull'
ORDER BY feature_id
LIMIT 20;

-- 4) ellipse
SELECT method, feature_id, cd_mun, sigla_uf, n_points, geom
FROM geo_sample.features
WHERE method = 'ellipse'
ORDER BY feature_id
LIMIT 20;

-- 5) grid_jitter
SELECT method, feature_id, cd_mun, sigla_uf, n_points, geom
FROM geo_sample.features
WHERE method = 'grid_jitter'
ORDER BY feature_id
LIMIT 20;

-- 6) interior
SELECT method, feature_id, cd_mun, sigla_uf, n_points, geom
FROM geo_sample.features
WHERE method = 'interior'
ORDER BY feature_id
LIMIT 20;

-- 7) quadtree
SELECT method, feature_id, cd_mun, sigla_uf, n_points, geom
FROM geo_sample.features
WHERE method = 'quadtree'
ORDER BY feature_id
LIMIT 20;

-- 8) boundary_strip
SELECT method, feature_id, cd_mun, sigla_uf, n_points, geom
FROM geo_sample.features
WHERE method = 'boundary_strip'
ORDER BY feature_id
LIMIT 20;

-- 9) micro_union
SELECT method, feature_id, cd_mun, sigla_uf, n_points, geom
FROM geo_sample.features
WHERE method = 'micro_union'
ORDER BY feature_id
LIMIT 20;

-- 10) poisson_grid
SELECT method, feature_id, cd_mun, sigla_uf, n_points, geom
FROM geo_sample.features
WHERE method = 'poisson_grid'
ORDER BY feature_id
LIMIT 20;