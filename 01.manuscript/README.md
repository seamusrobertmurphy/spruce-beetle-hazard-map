# Operational code

Across Alaska, for October 2014 to December 2016, this code derived SBSA v1, the 90 m spruce beetle susceptibility map, from Sentinel-1 radar scenes in Google Earth Engine. It holds the essential steps of [`manuscript-2026-11-26.qmd`](manuscript-2026-11-26.qmd), in the order the manuscript ran them.

The sections follow that order, from the radar correction to the release files. Each section shows its code and then its saved output. The code ran in R, which reached Earth Engine through its Python module. The manuscript's chunks add the data downloads, the caching of each saved output and the comparison tests.

<img src="../03.outputs/figures/figure2.png" width="100%" alt="Figure 2">

**Figure 2** Study workflow of radar data (blue), training (dark blue), prediction (green), validation (dark green) and comparison data (grey), with τ the backscatter threshold.

## Setup

```r
ee <- reticulate::import("ee")
ee$Initialize(project = "srmurphy")
asset_root <- "projects/srmurphy/assets"
rad <- pi / 180
```

## Radar correction

Each Sentinel-1 scene lost its swath edges and was corrected for ground slope, with layover and shadow masked.

```r
# Sentinel-1 GRD
# https://developers.google.com/earth-engine/datasets/catalog/COPERNICUS_S1_GRD
s1_all <- ee$ImageCollection("COPERNICUS/S1_GRD")$
  filter(ee$Filter$eq("instrumentMode", "IW"))$
  filter(ee$Filter$listContains("transmitterReceiverPolarisation", "VV"))
# Copernicus GLO-30 DEM
# https://developers.google.com/earth-engine/datasets/catalog/COPERNICUS_DEM_GLO30_2024_1
dem_tiles <- ee$ImageCollection("COPERNICUS/DEM/GLO30_2024_1")$select("DEM")
# slope and aspect on the grid of an Alaskan tile
dem <- dem_tiles$mosaic()$
  setDefaultProjection(dem_tiles$filterBounds(ee$Geometry$Point(-150, 62))$first()$projection())

# border noise mask of Mullissa et al. (2021)
edge_mask <- function(img) {
  ang <- img$select("angle")
  img$updateMask(ang$gt(30.63993)$And(ang$lt(45.23993)))
}

# volume-model slope correction of Vollrath et al. (2020), layover and shadow masked
flatten <- function(img, bands = c("VV", "VH")) {
  src <- img
  img <- edge_mask(img)
  theta <- img$select("angle")$multiply(rad)
  phi <- ee$Image$constant(ee$Terrain$aspect(img$select("angle"))$
                             reduceRegion(ee$Reducer$mean(), img$geometry(), 1000)$get("aspect"))$
    multiply(rad)
  a_r <- ee$Terrain$slope(dem)$multiply(rad)$tan()$
    multiply(phi$subtract(ee$Terrain$aspect(dem)$multiply(rad))$cos())$atan()
  g0 <- ee$Image$constant(10)$pow(img$select(bands)$divide(10))$divide(theta$cos())
  corr <- ee$Image$constant(pi / 2)$subtract(theta)$add(a_r)$tan()$
    divide(ee$Image$constant(pi / 2)$subtract(theta)$tan())
  g <- g0$divide(corr)
  ee$Image(g$log10()$multiply(10)$updateMask(a_r$lt(theta)$And(a_r$gt(theta$subtract(pi / 2))))$
    copyProperties(src, list("system:time_start", "relativeOrbitNumber_start")))
}
```

<img src="../03.outputs/figures/figureS1.png" width="100%" alt="Figure S1">

**Figure S1.** Sentinel-1 processing chain, from orbit file to mean backscatter.

## Forest mask

Forest was conifer top cover of 5% or more in 2015. West of 141° W, where that layer held no data, a LANDFIRE spruce class filled it.

```r
# ABoVE conifer top cover 2015 (Macander and Nelson 2022)
# https://doi.org/10.3334/ORNLDAAC/2032
con_asset <- file.path(asset_root, "sbsa/conifer_topcover_2015_alaska")
# LANDFIRE existing vegetation type 1.4.0, Alaska
# https://developers.google.com/earth-engine/datasets/catalog/LANDFIRE_Vegetation_EVT_v1_4_0
# classes naming white, Lutz or Sitka spruce
host_codes <- c(3600L, 3601L, 3603L, 3677L, 3679L, 3644L, 3654L, 3602L, 3606L, 3646L, 3648L, 3650L,
                3678L, 3780L, 3789L)
mask_rules <- list(
  conifer = ee$Image(con_asset)$gte(5),
  landfire = ee$ImageCollection("LANDFIRE/Vegetation/EVT/v1_4_0")$
    filter(ee$Filter$eq("system:index", "AK"))$first()$select("EVT")$
    remap(as.list(host_codes), as.list(rep(1L, length(host_codes))), 0L))
forest30 <- mask_rules$conifer
# FALSE lets the fill reach past the conifer layer's extent
forest_map30 <- mask_rules$conifer$unmask(
  mask_rules$landfire$updateMask(ee$Image$pixelLonLat()$select("longitude")$lt(-141)), FALSE)
```

## Angle slope

Backscatter fell with incidence angle. The slope was fitted over forest inside each of 150 scenes drawn at random, so that scenes of every orbit could be averaged together.

```r
# US Census TIGER/Line 2018 state boundaries
# https://developers.google.com/earth-engine/datasets/catalog/TIGER_2018_States
ak <- ee$FeatureCollection("TIGER/2018/States")$filter(ee$Filter$eq("NAME", "Alaska"))$geometry()
# the forested state without the far Aleutians
ak_box <- ee$Geometry$Rectangle(c(-170, 54, -129, 71.5), "EPSG:4326", FALSE)
# every VV scene over Alaska from October 2014 to December 2016
s1_pre <- s1_all$filterBounds(ak)$filterDate("2014-10-01", "2017-01-01")

fits <- s1_pre$randomColumn("r", 20261014L)$sort("r")$limit(150L)$map(function(img) {
  img <- ee$Image(img)
  ee$Feature(NULL, flatten(img, "VV")$rename("VV")$addBands(img$select("angle"))$
               updateMask(forest30)$select(list("angle", "VV"))$
               reduceRegion(ee$Reducer$linearFit(), img$geometry(), 300, maxPixels = 1e9,
                            tileScale = 4))$
    set(list(orbit = img$get("relativeOrbitNumber_start"),
             date = img$date()$format("YYYY-MM-dd")))
})
fits <- dplyr::bind_rows(lapply(fits$getInfo()$features,
                                function(f) Filter(Negate(is.null), f$properties)))
# dB per degree of incidence angle
angle_slope <- median(fits$scale, na.rm = TRUE)
```

Of the 150 scenes, 92 returned a fit, and their median slope was -0.0031 dB per degree ([`statewide_angle.csv`](../03.outputs/statewide_angle.csv)).

## Mean backscatter

Each scene was brought to the mid-swath angle of 38 degrees. The scenes were averaged in linear power, and the forest share of each 90 m cell was added.

```r
asset_id <- file.path(asset_root, "spruce_susceptibility_alaska_90m_v4")
norm_vv <- function(img) flatten(img, "VV")$rename("VV")$
  subtract(img$select("angle")$subtract(38)$multiply(angle_slope))$rename("VV")
# decibels to linear power
lin <- function(img) ee$Image$constant(10)$pow(img$divide(10))$rename("VV")
pre_vv <- s1_pre$map(norm_vv)
# the mean of every scene and the scene count in one pass
pooled_lin <- pre_vv$map(lin)$reduce(ee$Reducer$mean()$combine(ee$Reducer$count(),
                                                               sharedInputs = TRUE))
pooled_s1 <- ee$Image$cat(list(pooled_lin$select("VV_mean")$log10()$multiply(10)$rename("VV"),
                               pooled_lin$select("VV_count")$rename("scenes")))
# the 10 m cells averaged into each 90 m cell
at90 <- function(img, crs = "EPSG:3338") img$setDefaultProjection(crs, NULL, 10)$
  reduceResolution(ee$Reducer$mean(), maxPixels = 256L)
# forest as the share of the cell
pooled_image <- function(crs = "EPSG:3338") {
  s <- at90(forest_map30$unmask(0)$rename("forest"), crs)
  ee$Image$cat(list(pooled_s1, s))$updateMask(s$select("forest")$gt(0))
}
pooled <- pooled_image()

task <- ee$batch$Export$image$toAsset(image = pooled$multiply(100)$round()$toInt16(),
                                      description = "spruce_susceptibility_alaska_90m_v4",
                                      assetId = asset_id, region = ak_box, crs = "EPSG:3338",
                                      crsTransform = list(90, 0, 0, 0, -90, 0), maxPixels = 1e10,
                                      pyramidingPolicy = list(.default = "mean"), shardSize = 64L)
task$start()
```

The export wrote the 90 m layer on the Alaska Albers grid, stored at 100 times its value. Its public copy, without the scene count, is the Earth Engine asset `projects/srmurphy/assets/sbsa/sbsa_90m_v1`.

## Threshold

In the Susitna valley, the map was read on the cells of the 2021 severity map of Zwieback (2023). Youden's index set the backscatter threshold on those cells.

```r
# Zwieback (2023) spruce beetle outbreak severity, Southcentral Alaska 2021, 90 m
# https://doi.org/10.5281/zenodo.8423568
sev <- terra::trim(terra::rast("02.inputs/zwieback-severity/merged_ref_h_c90c.tif"))
# land held one row per cell of sev, with its dead crown fraction, its conifer top cover and the
# map's mean backscatter, VV_pooled, read from pooled_image("EPSG:32605")
land$class <- ifelse(land$sev >= 0.01, "dead",
                     ifelse(land$sev == 0 & land$conifer >= 5, "alive", NA))
lab_l <- !is.na(land$class)
dead_l <- land$class == "dead"

# the threshold with the largest sum of the two correct rates
youden <- function(x, y) {
  ok <- !is.na(x)
  x <- x[ok]
  y <- y[ok]
  th <- sort(unique(round(x, 2)))
  j <- sapply(th, function(t) mean(x[y] >= t) + mean(x[!y] < t) - 1)
  th[which.max(j)]
}
thr <- youden(land$VV_pooled[lab_l], dead_l[lab_l])
```

On 40 922 labelled cells, the threshold was -8.24 dB and the area under the curve was 0.87 ([`statewide_strip.csv`](../03.outputs/statewide_strip.csv)).

**Threshold map against the severity map.** UA, user's accuracy; PA, producer's accuracy. Source, [`model_confusion.csv`](../03.outputs/model_confusion.csv).

| Map | Attacked | Unattacked | UA (%) |
|---|---|---|---|
| Susceptible | 30 219 | 1 488 | 95.3 |
| Not susceptible | 3 956 | 5 259 | 57.1 |
| PA (%) | 88.4 | 77.9 |  |

## Survey validation

On the Kenai Peninsula, in the Matanuska-Susitna Borough and in the Interior, the map was tested against the aerial detection survey of 2016 to 2024.

```r
# US Census TIGER/Line 2018 county boundaries, by GEOID
# https://developers.google.com/earth-engine/datasets/catalog/TIGER_2018_Counties
regions <- list(kenai = "02122", matsu = "02170", copper = "02261",
                interior = c("02068", "02090", "02240"))
# USFS Forest Health Protection aerial detection survey, Alaska Region 10
# https://www.fs.usda.gov/foresthealth/docs/IDS_Data_for_Download/AK_Region10_AllYears.gdb.zip
# region_sample drew up to 5 000 attacked and 5 000 unattacked cells of each region from the
# survey and read the map at each
pooled_region <- lapply(names(regions),
                        function(nm) region_sample(regions[[nm]],
                                                   sprintf("02.inputs/derived/statewide_%s.csv",
                                                           nm),
                                                   img = pooled, prefix = paste0("pooled_", nm),
                                                   n = 5000))
names(pooled_region) <- names(regions)
region_auc <- sapply(pooled_region, function(s) {
  s$dead <- !is.na(s$year)
  # the 95% confidence interval of the AUC (DeLong et al. 1988)
  ci <- as.numeric(pROC::ci.auc(pROC::roc(s$dead[!is.na(s$VV)], s$VV[!is.na(s$VV)],
                                          levels = c(FALSE, TRUE), direction = "<",
                                          quiet = TRUE), method = "delong"))
  c(dead = sum(s$dead & !is.na(s$VV)), living = sum(!s$dead & !is.na(s$VV)),
    AUC_VV = auc_ok(s$VV, s$dead), VV_dead = mean(s$VV[s$dead], na.rm = TRUE),
    VV_living = mean(s$VV[!s$dead], na.rm = TRUE),
    # the share of each class the threshold rated susceptible
    above_dead = mean(s$VV[s$dead] >= thr, na.rm = TRUE),
    above_living = mean(s$VV[!s$dead] >= thr, na.rm = TRUE),
    AUC_lo = ci[1], AUC_hi = ci[3])
})
```

**Statewide map against the aerial detection survey.** AUC, area under the curve; CI, confidence interval; VV, mean backscatter in dB. Source, [`statewide_regions.csv`](../03.outputs/statewide_regions.csv).

| Region | Susceptible, attacked (%) | Susceptible, unattacked (%) | AUC | 95% CI | VV, attacked | VV, unattacked | Cells, attacked | Cells, unattacked |
|---|---|---|---|---|---|---|---|---|
| Kenai Peninsula | 79 | 47 | 0.71 | [0.70, 0.72] | -7.9 | -8.4 | 4 998 | 4 900 |
| Matanuska-Susitna | 75 | 40 | 0.72 | [0.71, 0.73] | -7.8 | -8.7 | 5 000 | 4 995 |
| Interior | 30 | 19 | 0.60 | [0.59, 0.62] | -8.7 | -9.0 | 5 000 | 4 147 |

The Copper River basin was excluded from the test, and its scores were reported in Table S3 of the supplement.

## Susceptible area

The 90 m layer was averaged into 1 km cells, and the forest and susceptible forest of each region were summed.

```r
a90 <- ee$Image(asset_id)$divide(100)
raw <- ee$Image(asset_id)
# a 90 m cell rated susceptible by the rule of the class map
sus90 <- raw$select("VV")$unmask(0)$gte(round(100 * thr))$
  And(raw$select("scenes")$unmask(0)$gt(0))
# the last band is the share of the 1 km cell that is forest rated susceptible
img <- ee$Image$cat(list(a90$select(list("VV", "scenes")), a90$select("forest")$unmask(0),
                         a90$select("forest")$multiply(sus90)$unmask(0)$rename("susceptible")))$
  reduceResolution(ee$Reducer$mean(), maxPixels = 256L)

# state held img, downloaded at 1 km and clipped to Alaska, and reg_sf the region polygons
state_area <- do.call(rbind, lapply(c(names(regions), "alaska"), function(nm) {
  v <- if (nm == "alaska") as.data.frame(terra::values(state)) else
    terra::extract(state, terra::vect(reg_sf[reg_sf$region == nm, ]), ID = FALSE)
  v <- v[!is.na(v$forest) & v$forest > 0, ]
  data.frame(region = nm, forest_km2 = sum(v$forest),
             susceptible_km2 = sum(v$susceptible, na.rm = TRUE),
             scenes = median(v$scenes, na.rm = TRUE))
}))
```

**Forest and susceptible forest by region.** Scenes, median Sentinel-1 scenes per forest cell. Source, [`statewide_area.csv`](../03.outputs/statewide_area.csv).

| Region | Forest (km²) | Susceptible (km²) | Susceptible (%) | Scenes |
|---|---|---|---|---|
| Kenai Peninsula | 9 347 | 5 603 | 60 | 49 |
| Matanuska-Susitna | 17 750 | 8 381 | 47 | 57 |
| Interior | 70 639 | 10 105 | 14 | 69 |
| Alaska | 446 963 | 81 945 | 18 | 55 |

<img src="../03.outputs/figures/figure3.png" width="100%" alt="Figure 3">

**Figure 3** Forest rated susceptible per 1 km cell, from none (grey) to all (dark blue), with sparse forest (pale grey), unmapped southeast Alaska (darker grey), survey regions (black), Copper River basin (dashed) and validation strip (frame).

## Class map

The threshold classed each 90 m cell of the layer.

```r
class_asset <- file.path(asset_root, "spruce_susceptibility_alaska_90m_class_v4")
a90 <- ee$Image(asset_id)
thr100 <- round(100 * thr)
# 1 no forest, 2 forest below the threshold, 3 forest at or above it, 4 forest no scene covered
cls <- a90$select("forest")$unmask(0)$gt(0)$
  multiply(ee$Image(1)$add(a90$select("VV")$unmask(0)$gte(thr100))$
             where(a90$select("scenes")$unmask(0)$eq(0), 3))$
  add(1)$clip(ak)$rename("class")$toByte()

task <- ee$batch$Export$image$toAsset(image = cls,
                                      description = "spruce_susceptibility_alaska_90m_class_v4",
                                      assetId = class_asset, region = ak_box, crs = "EPSG:3338",
                                      crsTransform = list(90, 0, 0, 0, -90, 0), maxPixels = 1e10,
                                      pyramidingPolicy = list(.default = "mode"))
task$start()
```

The public copy of the class map is the Earth Engine asset `projects/srmurphy/assets/sbsa/sbsa_class_v1`. A [viewer](https://srmurphy.projects.earthengine.app/view/spruce-beetle-susceptibility-map) draws both layers.

## Release files

Both assets were read back in tiles, clipped to the state and written as Cloud Optimized GeoTIFFs.

```r
# full_tiles and class_tiles held the two assets downloaded on their own grid
# three Int16 bands, -32768 where the cell holds no forest or lies outside the state
sf::gdal_utils("buildvrt", full_tiles, vrt, quiet = TRUE)
sf::gdal_utils("translate", vrt, full_tif,
               options = c("-of", "COG", "-co", "COMPRESS=DEFLATE", "-co", "PREDICTOR=2", "-co",
                           "RESAMPLING=AVERAGE", "-co", "BIGTIFF=IF_SAFER", "-co",
                           "NUM_THREADS=ALL_CPUS"),
               quiet = TRUE)
# one Byte band, 0 outside the state
sf::gdal_utils("buildvrt", class_tiles, cvrt, options = c("-srcnodata", "0", "-vrtnodata", "0"),
               quiet = TRUE)
cl <- terra::rast(cvrt)
levels(cl) <- data.frame(id = 1:4,
                         class = c("no forest", "forest below threshold", "susceptible",
                                   "forest, no radar scene"))
terra::coltab(cl) <- data.frame(value = 1:4, col = c("#f0f0f0", "#a1d99b", "#d7301f", "#9e9ac8"))
terra::writeRaster(cl, class_tif, filetype = "COG", datatype = "INT1U", NAflag = 0,
                   gdal = c("COMPRESS=DEFLATE", "RESAMPLING=NEAREST", "BIGTIFF=IF_SAFER",
                            "NUM_THREADS=ALL_CPUS"),
                   overwrite = TRUE)
```

The published files are [`sbsa_90m_v1.tif`](../03.outputs/sbsa-v1/sbsa_90m_v1.tif) and [`sbsa_class_v1.tif`](../03.outputs/sbsa-v1/sbsa_class_v1.tif), described in their [README](../03.outputs/sbsa-v1/README.md). They are also in Zenodo at https://doi.org/10.5281/zenodo.24750105.
