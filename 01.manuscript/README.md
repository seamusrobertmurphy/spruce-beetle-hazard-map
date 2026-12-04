# Mapping spruce beetle susceptibility in Alaska’s unattacked stands using Sentinel-1 radar backscatter

<img src="../03.outputs/figures/figure2.png" width="100%" alt="Figure 2">

**Figure 2** Study workflow of radar data (blue), training (dark blue), prediction (green), validation (dark green) and comparison data (grey), with τ the backscatter threshold.

The latest manuscript is the dated Quarto file, [`manuscript-2026-11-26.qmd`](manuscript-2026-11-26.qmd), and `quarto render manuscript-2026-11-26.qmd --to docx` rebuilds it.

## Setup

```r
easypackages::packages("bslib", "blockCV", "e1071", "exactextractr", "elevatr", "gdalcubes",
                       "gdalUtilities", "geojsonsf", "geos", "ggplot2", "ggstats", "ggspatial",
                       "ggmap", "ggplotify", "ggpubr", "ggrepel", "giscoR", "hdf5r", "httr",
                       "httr2", "htmltools", "jsonlite", "leaflet.providers", "leafem", "libgeos",
                       "luz", "lwgeom", "leaflet", "leafgl", "ncdf4", "nnet", "openxlsx",
                       "parallel", "plotly", "patchwork", "randomForest", "ranger", "raster",
                       "Rcpp", "RcppArmadillo", "readr", "reticulate", "RColorBrewer", "reactable",
                       "rgl", "rsconnect", "RStoolbox", "rts", "rgee", "s2", "sf", "scales", "sits",
                       "spdep", "stars", "stringr", "supercells", "terra", "testthat", "tidyverse",
                       "tidyterra", "tools", "tmap", "tmaptools", "terrainr", "xgboost", prompt = F)

sidecars <- list.files(".", pattern = "^\\._", recursive = T, all.files = T, full.names = T)
file.remove(sidecars)

knitr::opts_knit$set(root.dir = here::here())

py_pref <- c("/opt/local/bin/python3.12", Sys.which("python3.12"), Sys.which("python3"))
py <- py_pref[py_pref != "" & file.exists(py_pref)][1]
if (!is.na(py)) Sys.setenv(RETICULATE_PYTHON = py)

ee_module <- tryCatch(reticulate::import("ee"), error = function(e) NULL)
ee_project <- "srmurphy"
asset_root <- "projects/srmurphy/assets"
suppressWarnings(rm(list = "ee"))
ee_signed_in <- FALSE
makeActiveBinding("ee", function() {
  if (is.null(ee_module))
    stop("the Earth Engine python module 'ee' is not installed on this machine")
  if (!ee_signed_in) {
    ee_module$Initialize(project = ee_project)
    ee_signed_in <<- TRUE
  }
  ee_module
}, environment())

ee_tile_url <- function(ee_image, vis_params) {
  ee_image$getMapId(vis_params)$tile_fetcher$url_format
}

ee_to_sf <- function(fc) {
  geojsonsf::geojson_sf(jsonlite::toJSON(fc$getInfo(), auto_unbox = T))
}

fmt_tbl <- function(df, right = NULL, caption = NULL) {
  right_cols <- union(names(df)[vapply(df, is.numeric, TRUE)], right)
  left_cols <- setdiff(names(df), right_cols)
  ft <- flextable::flextable(df)
  ft <- flextable::fontsize(ft, size = 11, part = "all")
  ft <- flextable::align(ft, align = "center", part = "header")
  if (length(right_cols)) ft <- flextable::align(ft, j = right_cols, align = "right", part = "body")
  if (length(left_cols)) ft <- flextable::align(ft, j = left_cols, align = "left", part = "body")
  ft <- flextable::line_spacing(ft, space = 1, part = "all")
  ft <- flextable::padding(ft, padding.top = 1, padding.bottom = 1, part = "all")
  if (!is.null(caption)) ft <- flextable::set_caption(ft, caption)
  flextable::set_table_properties(ft, layout = "autofit", width = 1)
}

th <- theme_bw(base_size = 8) + theme(panel.grid.minor = element_blank(),
                                      plot.title = element_text(face = "bold", size = 8.5))

tmap::tmap_mode("plot")
in_km <- function(x, km = "+proj=utm +zone=5 +datum=WGS84 +units=km +no_defs") {
  if (!inherits(x, "SpatRaster")) return(sf::st_transform(x, km))
  ext(x) <- as.vector(ext(x)) / 1000
  crs(x) <- km
  x
}

frame_at_scale <- function(x, scale, width_in, height_in, crs = "EPSG:32605") {
  bb <- sf::st_bbox(sf::st_transform(x, crs))
  cx <- mean(bb[c("xmin", "xmax")])
  cy <- mean(bb[c("ymin", "ymax")])
  hw <- width_in * 0.0254 * scale / 2
  hh <- height_in * 0.0254 * scale / 2
  sf::st_bbox(c(xmin = cx - hw, ymin = cy - hh, xmax = cx + hw, ymax = cy + hh),
              crs = sf::st_crs(crs))
}

scale_label <- function(scale) paste0("1:", format(scale, big.mark = " ", scientific = F))

map_frame <- function(title, legend = tmap::tm_pos_out("right", "center"), ...) {
  tmap::tm_grid(lines = T, labels.size = 0.55, lwd = 0.2) +
    tmap::tm_compass(position = c("left", "top"), size = 1.2, text.size = 0.5) +
    tmap::tm_title(title, size = 0.8, fontface = "bold") +
    tmap::tm_layout(frame = T, inner.margins = 0, outer.margins = c(0.08, 0.08, 0.01, 0.01),
                    legend.position = legend, legend.text.size = 0.55, legend.title.size = 0.65,
                    component.autoscale = F)
}
```

## Study area

```r
# Zwieback et al. (2024) dead spruce crown labels, Zenodo https://doi.org/10.5281/zenodo.10569990,
# CC-BY 4.0.
# The list files name the WorldView-2 image each area was delineated on.
lab_dir <- "02.inputs/zwieback-labels"
areas <- rbind(transform(read.csv(file.path(lab_dir, "gpkg/list"), colClasses = "character"),
                         set = "training", dir = "gpkg"),
               transform(read.csv(file.path(lab_dir, "gpkg_validation/list_validation"),
                                  colClasses = "character"),
                         set = "test", dir = "gpkg_validation"))
areas$year <- ifelse(areas$image == "014782712010_01", 2021L, 2013L)
read_area <- function(i) lapply(c(extent = "_extent.gpkg", crowns = "_labels.gpkg"),
                                function(s) sf::st_read(file.path(lab_dir, areas$dir[i],
                                                                  paste0(areas$roi[i], s)),
                                                        quiet = TRUE))
info <- lapply(seq_len(nrow(areas)), read_area)
areas <- sf::st_sf(areas, crowns = sapply(info, function(a) nrow(a$crowns)),
                   geometry = do.call(c, lapply(info, function(a) sf::st_geometry(a$extent))))
cells_csv <- "02.inputs/derived/tile_cells.csv"
if (!file.exists(cells_csv)) write.csv(do.call(rbind,
                                               lapply(which(areas$year == 2021), function(i) {
  a <- info[[i]]
  b <- sf::st_bbox(a$extent)
  tpl <- terra::rast(xmin = floor(b$xmin / 10) * 10, xmax = ceiling(b$xmax / 10) * 10,
                     ymin = floor(b$ymin / 10) * 10, ymax = ceiling(b$ymax / 10) * 10,
                     resolution = 10, crs = "EPSG:32605")
  f <- if (nrow(a$crowns)) terra::rasterize(terra::vect(a$crowns), tpl,
                                            cover = TRUE) else terra::init(tpl, 0)
  f[is.na(f)] <- 0
  d <- setNames(as.data.frame(f, xy = TRUE), c("x", "y", "dead"))
  data.frame(roi = areas$roi[i], set = areas$set[i],
             d[sf::st_intersects(sf::st_as_sf(d, coords = c("x", "y"), crs = 32605), a$extent,
                                 sparse = FALSE)[, 1], ])
})), cells_csv, row.names = FALSE)
cells <- read.csv(cells_csv, colClasses = c(roi = "character"))
used <- areas[areas$year == 2021, ]
```

```r
# USFS Forest Health Protection aerial detection survey damage areas, Alaska Region 10, all years.
# https://www.fs.usda.gov/foresthealth/docs/IDS_Data_for_Download/AK_Region10_AllYears.gdb.zip
# United States Census Bureau cartographic boundary file of states, 2023, 1:20,000,000.
# https://www2.census.gov/geo/tiger/GENZ2023/shp/cb_2023_us_state_20m.zip
# US Census TIGER/Line 2018 county boundaries, Earth Engine TIGER/2018/Counties (row
# `TIGER/2018/Counties` of 02.inputs/README.md).
# https://developers.google.com/earth-engine/datasets/catalog/TIGER_2018_Counties
# Natural Earth 1:10m rivers (layer rivers) and the US Census Bureau TIGER/Line places of Alaska
# (layer places_census, NAD83), held in 02.inputs/context/naturalearth.gpkg (row
# `naturalearth.gpkg` of 02.inputs/README.md).
# https://www.naturalearthdata.com/downloads/10m-physical-vectors/ and
# https://www.census.gov/geographies/mapping-files/time-series/geo/tiger-line-file.html
# Natural Earth 1:50m countries through the rnaturalearth package.
# https://www.naturalearthdata.com/downloads/50m-cultural-vectors/
# Terrain Tiles (Mapzen elevation, AWS Open Data) through the elevatr package, cached as
# 02.inputs/context/alaska_dem_z6.tif and insets_dem_z7_nenana.tif (row `terrain-tiles` of
# 02.inputs/README.md).
# https://registry.opendata.aws/terrain-tiles/
ads_ak <- sf::st_transform(sf::st_read("02.inputs/ids-region10/AK_Region10_AllYears.gdb",
  quiet = TRUE,
  query = paste("SELECT SURVEY_YEAR, Shape FROM DAMAGE_AREAS_FLAT_AllYears_AK_Rgn10",
                "WHERE DCA_CODE = 11009 AND SURVEY_YEAR BETWEEN 2016 AND 2024")
), 3338)
frame <- sf::st_as_sfc(sf::st_bbox(sf::st_buffer(
  sf::st_convex_hull(sf::st_union(sf::st_transform(used, 3338))), 20000)))
# Zwieback (2023) spruce beetle outbreak severity, Southcentral Alaska 2021, 90 m, Zenodo
# https://doi.org/10.5281/zenodo.8423568, no licence declared, validation use only (row
# `zwieback-severity/` of 02.inputs/README.md).
# With no licence it is not redistributed, so a copy that lacks it fetches the same file, md5
# 883790aca792bf8d9ddeed1db580289a, from the author's record
sev_tif <- "02.inputs/zwieback-severity/merged_ref_h_c90c.tif"
if (!file.exists(sev_tif)) {
  dir.create(dirname(sev_tif), recursive = TRUE, showWarnings = FALSE)
  download.file("https://zenodo.org/api/records/8423569/files/merged_ref_h_c90c.tif/content",
                sev_tif, mode = "wb")
}
sev_ext <- terra::trim(terra::rast("02.inputs/zwieback-severity/merged_ref_h_c90c.tif"))
strip_poly <- sf::st_transform(
  sf::st_as_sfc(sf::st_bbox(setNames(as.vector(terra::ext(sev_ext))[c(1, 3, 2, 4)],
                                     c("xmin", "ymin", "xmax", "ymax")),
                            crs = sf::st_crs(terra::crs(sev_ext)))),
  3338)
ads <- sf::st_intersection(ads_ak, sf::st_buffer(strip_poly, 20000))
states_zip <- "02.inputs/context/cb_2023_us_state_20m.zip"
if (!file.exists(states_zip)) download.file(
  "https://www2.census.gov/geo/tiger/GENZ2023/shp/cb_2023_us_state_20m.zip", states_zip,
  mode = "wb")
alaska <- sf::st_transform(subset(sf::st_read(file.path("/vsizip", states_zip,
                                                        "cb_2023_us_state_20m.shp"),
                                              quiet = TRUE),
                                  STUSPS == "AK"),
                           3338)
regions <- list(kenai = "02122", matsu = "02170", copper = "02261",
                interior = c("02068", "02090", "02240"))
region_names <- c(kenai = "Kenai Peninsula", matsu = "Matanuska-Susitna", copper = "Copper River",
                  interior = "Interior")
regions_geojson <- "02.inputs/context/regions_tiger2018.geojson"
if (!file.exists(regions_geojson))
  download.file(ee$FeatureCollection("TIGER/2018/Counties")$
                  filter(ee$Filter$inList("GEOID", as.list(unname(unlist(regions)))))$
                  getDownloadURL("geojson"), regions_geojson, quiet = TRUE)
cty <- sf::st_transform(sf::st_read(regions_geojson, quiet = TRUE), 3338)
reg_sf <- sf::st_cast(do.call(rbind, lapply(names(regions), function(nm) {
  sf::st_sf(region = nm,
            geometry = sf::st_union(sf::st_geometry(cty[cty$GEOID %in% regions[[nm]], ])))
})), "MULTIPOLYGON")
reg_sf$name <- region_names[reg_sf$region]
ne_gpkg <- "02.inputs/context/naturalearth.gpkg"
rivers <- sf::st_transform(sf::st_read(ne_gpkg, layer = "rivers", quiet = TRUE), 3338)
towns <- sf::st_transform(sf::st_read(ne_gpkg, layer = "places_census", quiet = TRUE)[, "name"],
                          3338)
towns <- towns[towns$name %in% c("Anchorage", "Fairbanks", "Juneau", "Kenai", "Homer", "Seward",
                                 "Palmer", "Talkeetna", "Cantwell", "Healy", "Nenana", "Anderson",
                                 "Nome", "Bethel"), ]
towns <- towns[!duplicated(towns$name), ]
sf::st_geometry(towns) <- "geometry"
sf::st_geometry(rivers) <- "geometry"
box_ll <- sf::st_as_sfc(sf::st_bbox(c(xmin = -180, ymin = 48, xmax = -100, ymax = 78), crs = 4326))
countries <- sf::st_transform(sf::st_make_valid(sf::st_crop(
  sf::st_make_valid(rnaturalearth::ne_countries(scale = "medium", country = "Canada",
                                                returnclass = "sf")),
  box_ll)), 3338)
rivers <- sf::st_intersection(sf::st_make_valid(rivers),
                              sf::st_union(c(sf::st_geometry(alaska), sf::st_geometry(countries))))
dem_tif <- "02.inputs/context/alaska_dem_z6.tif"
if (!file.exists(dem_tif)) terra::writeRaster(
  terra::rast(elevatr::get_elev_raster(alaska, z = 6, clip = "locations")), dem_tif)
hill <- function(d, z = 3) {
  s <- terra::terrain(d * z, c("slope", "aspect"), unit = "radians")
  h <- terra::shade(s$slope, s$aspect, angle = 45, direction = 315)
  terra::crs(h) <- "EPSG:3338"
  h
}
hs_state <- hill(terra::rast(dem_tif), 8)
pad_box <- function(x, pad, pad_x = 0) {
  b <- sf::st_bbox(sf::st_buffer(sf::st_as_sfc(sf::st_bbox(x)), pad))
  b["xmin"] <- b["xmin"] - pad_x
  b["xmax"] <- b["xmax"] + pad_x
  sf::st_as_sfc(b)
}
box_a <- pad_box(rbind(towns[towns$name %in% c("Anchorage", "Kenai", "Homer", "Seward", "Palmer",
                                               "Talkeetna"),
                             "name"],
                       sf::st_sf(name = "strip", geometry = strip_poly)),
                 40000, 90000)
box_b <- pad_box(towns[towns$name %in% c("Cantwell", "Healy", "Nenana", "Fairbanks"), ], 40000)
same_shape <- function(b, ratio) {
  bb <- sf::st_bbox(b)
  w <- unname(bb["xmax"] - bb["xmin"])
  h <- unname(bb["ymax"] - bb["ymin"])
  if (w / h < ratio) {
    d <- (h * ratio - w) / 2
    bb["xmin"] <- bb["xmin"] - d
    bb["xmax"] <- bb["xmax"] + d
  } else {
    d <- (w / ratio - h) / 2
    bb["ymin"] <- bb["ymin"] - d
    bb["ymax"] <- bb["ymax"] + d
  }
  sf::st_as_sfc(bb)
}
box_a <- same_shape(box_a, 1.25)
box_b <- same_shape(box_b, 1.25)
dy <- sf::st_bbox(box_a)[["ymax"]] - sf::st_bbox(box_b)[["ymin"]] + 15e3
if (dy > 0) {
  box_a <- sf::st_set_crs(box_a - c(0, dy / 2), 3338)
  box_b <- sf::st_set_crs(box_b + c(0, dy / 2), 3338)
}
panel_letter <- function(b, lab) {
  bb <- sf::st_bbox(b)
  annotate("label", x = bb["xmin"] + 0.06 * (bb["xmax"] - bb["xmin"]),
           y = bb["ymax"] - 0.07 * (bb["ymax"] - bb["ymin"]), label = lab, size = 3.4,
           fontface = "bold", label.size = 0.2)
}
ins_tif <- "02.inputs/context/insets_dem_z7_nenana.tif"
if (!file.exists(ins_tif)) terra::writeRaster(
  terra::rast(elevatr::get_elev_raster(sf::st_as_sf(sf::st_union(box_a, box_b)), z = 7,
                                       clip = "bbox")),
  ins_tif)
hs_ins <- terra::mask(hill(terra::rast(ins_tif)), terra::vect(alaska))
grat <- function(b) {
  bb <- sf::st_bbox(b)
  g <- sf::st_graticule(b, lat = 55:70, lon = seq(-170, -140, 2), ndiscr = 200)
  seg <- function(x0, y0, x1, y1) sf::st_sfc(sf::st_linestring(rbind(c(x0, y0), c(x1, y1))),
                                             crs = 3338)
  edge <- list(E = seg(bb[["xmin"]], bb[["ymax"]] - 1, bb[["xmax"]], bb[["ymax"]] - 1),
               N = seg(bb[["xmax"]] - 1, bb[["ymin"]], bb[["xmax"]] - 1, bb[["ymax"]]))
  at <- t(sapply(seq_len(nrow(g)), function(i) {
    p <- sf::st_intersection(sf::st_geometry(g)[i], edge[[g$type[i]]])
    if (length(p)) sf::st_coordinates(p)[1, 1:2] else c(NA, NA)
  }))
  lab <- data.frame(x = at[, 1], y = at[, 2], type = g$type,
                    lab = paste0(abs(g$degree), "° ", ifelse(g$type == "E", "W", "N")))
  rx <- (lab$x - bb[["xmin"]]) / (bb[["xmax"]] - bb[["xmin"]])
  ry <- (lab$y - bb[["ymin"]]) / (bb[["ymax"]] - bb[["ymin"]])
  keep <- !is.na(lab$x) & !(lab$type == "N" & (ry < 0.15 | ry > 0.88)) &
    !(lab$type == "E" & (rx < 0.15 | rx > 0.88))
  list(lines = g, labs = lab[keep, ])
}
panel <- function(hs, xlim, ylim, tw, text_size = 2.85, river_lwd = 0.25, scale_hint = 0.25,
                  scale_loc = "bl", gr = NULL) ggplot() +
  geom_sf(data = countries, fill = "#E6E2D8", colour = NA) +
  tidyterra::geom_spatraster(data = hs) +
  scale_fill_gradient(low = "grey45", high = "white", na.value = NA, guide = "none") +
  geom_sf(data = alaska, fill = "#EEDFB8", alpha = 0.5, colour = "grey35", linewidth = 0.2) +
  (if (!is.null(gr)) geom_sf(data = gr$lines, colour = "#3333334D", linewidth = 0.15)) +
  geom_sf(data = rivers, colour = "#3F7FBF", linewidth = river_lwd) +
  geom_sf(data = ads_ak, fill = "#C0392B", colour = "#C0392B", linewidth = 0.1) +
  geom_sf(data = reg_sf, aes(linetype = I(ifelse(region == "copper", "dashed", "solid"))),
          fill = NA, colour = "black", linewidth = 0.4) +
  geom_sf(data = strip_poly, fill = NA, colour = "#1F618D", linewidth = 0.8) +
  geom_sf(data = tw, colour = "black", fill = "#2ECC40", shape = 21, size = 1.6, stroke = 0.3) +
  ggrepel::geom_text_repel(data = tw, aes(label = name, geometry = geometry),
                           stat = "sf_coordinates", size = text_size, fontface = "bold", seed = 2,
                           min.segment.length = 0, box.padding = 0.25) +
  (if (!is.null(gr)) geom_label(data = gr$labs,
                                aes(x, y, label = lab, hjust = ifelse(type == "E", -0.1, 1.1),
                                    vjust = ifelse(type == "E", 1.4, -0.4)),
                                size = 2.85, colour = "grey30",
                                fill = "#FFFFFF80", border.colour = NA,
                                label.padding = grid::unit(0.3, "mm"),
                                label.r = grid::unit(0, "mm"))) +
  ggspatial::annotation_scale(location = scale_loc, width_hint = scale_hint, text_cex = 0.7,
                              height = grid::unit(0.12, "cm"), plot_unit = "m",
                              unit_category = "metric") +
  coord_sf(xlim = xlim, ylim = ylim, expand = FALSE, datum = NA) +
  labs(x = NULL, y = NULL) +
  th +
  theme(panel.background = element_rect(fill = "#CFE3F3"),
        panel.border = element_rect(colour = "black", fill = NA, linewidth = 0.5),
        panel.grid.major = element_blank(), axis.text = element_blank(),
        axis.ticks = element_blank(), plot.margin = grid::unit(c(1, 1, 1, 1), "pt"))
main_towns <- towns[towns$name %in% c("Anchorage", "Fairbanks", "Juneau", "Nome", "Bethel"), ]
box_lab <- function(b, lab) annotate("label", x = sf::st_bbox(b)["xmin"] + 30000,
                                     y = sf::st_bbox(b)["ymax"] - 40000, label = lab, size = 2.85,
                                     fontface = "bold", label.size = 0.2,
                                     label.padding = grid::unit(0.1, "lines"))
main <- panel(hs_state, c(-1.55e6, 1.45e6), c(4.2e5, 2.35e6), main_towns, text_size = 2.85,
              river_lwd = 0.2, scale_hint = 0.2) +
  geom_sf(data = box_a, fill = NA, colour = "black",
          linewidth = 0.5) + geom_sf(data = box_b, fill = NA, colour = "black",
                                     linewidth = 0.5) + box_lab(box_a, "A") + box_lab(box_b, "B") +
  ggrepel::geom_label_repel(data = reg_sf[reg_sf$region != "copper", ],
                            aes(label = name, geometry = geometry), stat = "sf_coordinates",
                            size = 2.85, label.size = 0.2, seed = 1, min.segment.length = 0,
                            nudge_x = c(-300000, -380000, 420000),
                            nudge_y = c(-230000, 170000, 260000)) +
  ggspatial::annotation_north_arrow(location = "tr",
                                    style = ggspatial::north_arrow_minimal(text_size = 8),
                                    height = grid::unit(0.9, "cm"), width = grid::unit(0.6, "cm")) +
  coord_sf(xlim = c(-1.55e6, 1.45e6), ylim = c(4.2e5, 2.35e6), expand = FALSE, datum = NA)
pan_a <- panel(hs_ins, sf::st_bbox(box_a)[c("xmin", "xmax")], sf::st_bbox(box_a)[c("ymin", "ymax")],
               towns[towns$name %in% c("Anchorage", "Kenai", "Homer", "Seward", "Palmer",
                                       "Talkeetna"), ],
               scale_hint = 0.35, scale_loc = "br", gr = grat(box_a)) + panel_letter(box_a, "A")
pan_b <- panel(hs_ins, sf::st_bbox(box_b)[c("xmin", "xmax")], sf::st_bbox(box_b)[c("ymin", "ymax")],
               towns[towns$name %in% c("Cantwell", "Healy", "Nenana", "Anderson", "Fairbanks"), ],
               scale_hint = 0.35, scale_loc = "br", gr = grat(box_b)) + panel_letter(box_b, "B")
patchwork::wrap_plots(main, patchwork::wrap_plots(pan_a, pan_b, nrow = 1), ncol = 1,
                      heights = c(1 / 1.554, 0.5 / 1.25))
```

<img src="../03.outputs/figures/figure1.png" width="100%" alt="Figure 1">

**Figure 1** Study area map of spruce beetle damage 2016–2024 (red), survey regions (black), Copper River basin (dashed), validation strip (blue), Cook Inlet and Susitna valley (A) and Nenana River (B).

```r
# Zwieback (2023) spruce beetle outbreak severity, Southcentral Alaska 2021, 90 m, Zenodo
# https://doi.org/10.5281/zenodo.8423568, no licence declared, validation use only (row
# `zwieback-severity/` of 02.inputs/README.md).
# the severity map, whose extent is the strip; read again by the landscape chunk below
sev <- terra::trim(terra::rast("02.inputs/zwieback-severity/merged_ref_h_c90c.tif"))
```

## Radar correction

```r
# Sentinel-1 GRD, Earth Engine COPERNICUS/S1_GRD.
# https://developers.google.com/earth-engine/datasets/catalog/COPERNICUS_S1_GRD
# Copernicus GLO-30 DEM, Earth Engine COPERNICUS/DEM/GLO30_2024_1.
# https://developers.google.com/earth-engine/datasets/catalog/COPERNICUS_DEM_GLO30_2024_1
delayedAssign("s1",
              ee$ImageCollection("COPERNICUS/S1_GRD")$filter(ee$Filter$eq("instrumentMode", "IW"))$
              filter(ee$Filter$listContains("transmitterReceiverPolarisation", "VH")))
delayedAssign("dem_tiles", ee$ImageCollection("COPERNICUS/DEM/GLO30_2024_1")$select("DEM"))
delayedAssign("dem", dem_tiles$mosaic()$
                setDefaultProjection(dem_tiles$filterBounds(ee$Geometry$Point(-150, 62))$
                                       first()$projection()))
rad <- pi / 180
edge_mask <- function(img) {
  ang <- img$select("angle")
  img$updateMask(ang$gt(30.63993)$And(ang$lt(45.23993)))
}
flatten <- function(img, bands = c("VV", "VH"), smooth = FALSE) {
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
  if (smooth) g <- g$focalMean(1.5)
  ee$Image(g$log10()$multiply(10)$updateMask(a_r$lt(theta)$And(a_r$gt(theta$subtract(pi / 2))))$
    copyProperties(src, list("system:time_start", "relativeOrbitNumber_start")))
}
mean_lin <- function(col)
  col$map(function(img) ee$Image$constant(10)$pow(ee$Image(img)$divide(10)))$mean()
to_db <- function(img) img$log10()$multiply(10)
orbits <- c(65L, 131L)
delayedAssign("s1_all", ee$ImageCollection("COPERNICUS/S1_GRD")$
                filter(ee$Filter$eq("instrumentMode", "IW"))$
                filter(ee$Filter$listContains("transmitterReceiverPolarisation", "VV")))
```

<img src="../03.outputs/figures/figureS1.png" width="100%" alt="Figure S1">

**Figure S1.** Sentinel-1 processing chain, from orbit file to mean backscatter.

## Conifer cover

```r
# ABoVE modelled top cover by plant functional type over Alaska and Yukon, conifer top cover of
# 2015 and 2020 (Macander and Nelson 2022), ORNL DAAC https://doi.org/10.3334/ORNLDAAC/2032, row
# `covariates/` of 02.inputs/README.md; the files need an Earthdata login in ~/.netrc.
# https://data.ornldaac.earthdata.nasa.gov/protected/above/AK_Yukon_PFT_TopCover/data/ABoVE_PFT_Top_Cover_ConiferTree_2015.tif
# and
# https://data.ornldaac.earthdata.nasa.gov/protected/above/AK_Yukon_PFT_TopCover/data/ABoVE_PFT_Top_Cover_ConiferTree_2020.tif
con_file <- function(y) sprintf("02.inputs/covariates/conifer_topcover_%d_alaska.tif", y)
for (y in c(2015L, 2020L)) {
  raw <- sprintf("02.inputs/covariates/ABoVE_PFT_Top_Cover_ConiferTree_%d.tif", y)
  if (!file.exists(con_file(y)) && !file.exists(raw)) {
    ck <- tempfile()
    download.file(
      paste0("https://data.ornldaac.earthdata.nasa.gov/protected/above/AK_Yukon_PFT_TopCover/data/",
             basename(raw)),
      raw, method = "curl", extra = paste("--netrc -L -c", ck, "-b", ck), mode = "wb")
  }
  if (!file.exists(con_file(y))) {
    r <- terra::rast(raw)
    terra::crop(r,
                terra::project(terra::vect(sf::st_read("02.inputs/context/alaska_tiger2018.geojson",
                                                       quiet = TRUE)),
                               terra::crs(r)),
                mask = TRUE, filename = con_file(y), datatype = "INT1U", NAflag = 255,
                gdal = c("COMPRESS=DEFLATE", "TILED=YES"))
  }
}
con_ak <- con_file(2020L)
con_asset <- file.path(asset_root, "sbsa/conifer_topcover_2015_alaska")
conifer <- terra::rast(con_ak)
```

## Severity strip

```r
# Zwieback (2023) spruce beetle outbreak severity, Southcentral Alaska 2021, 90 m, Zenodo
# https://doi.org/10.5281/zenodo.8423568, no licence declared, validation use only (row
# `zwieback-severity/` of 02.inputs/README.md).
sev <- terra::trim(terra::rast("02.inputs/zwieback-severity/merged_ref_h_c90c.tif"))
land_tif <- "02.inputs/derived/landscape_s1_levels.tif"
if (!file.exists(land_tif)) {
  eras <- list(pre = c("2014-10-01", "2017-01-01"), late = c("2019-06-01", "2021-09-01"))
  level <- function(o, e)
    mean_lin(s1_all$filter(ee$Filter$eq("relativeOrbitNumber_start", o))$
               filterDate(eras[[e]][1], eras[[e]][2])$map(function(img) flatten(img, "VV")))$
      rename(paste0("VV", o, "_", e))
  img <- ee$Image$cat(unname(Map(level, rep(orbits, 2), rep(names(eras), each = 2)))) |> to_db()
  e <- as.vector(terra::ext(sev))
  rows <- split(seq_len(nrow(sev)), ceiling(seq_len(nrow(sev)) / 10))
  tile_dir <- "02.inputs/derived/landscape_tiles"
  dir.create(tile_dir, showWarnings = FALSE)
  for (r in rows) {
    f <- file.path(tile_dir, sprintf("rows_%03d.tif", min(r)))
    if (file.exists(f)) next
    url <- img$getDownloadURL(list(crs = "EPSG:32605",
                                   crs_transform = c(90, 0, e[1], 0, -90, e[4] - (min(r) - 1) * 90),
                                   dimensions = c(ncol(sev), length(r)), format = "GEO_TIFF",
                                   filePerBand = FALSE))
    for (attempt in 1:4) if (inherits(try(download.file(url, f, mode = "wb", quiet = TRUE),
                                          silent = TRUE),
                                      "try-error")) {
      unlink(f)
      Sys.sleep(30)
    } else break
    if (!file.exists(f)) stop("tile ", f, " did not download")
  }
  terra::writeRaster(terra::merge(terra::sprc(lapply(list.files(tile_dir, "^rows_.*\\.tif$",
                                                                full.names = TRUE),
                                                     terra::rast))),
                     land_tif)
}
lv <- terra::rast(land_tif)
names(lv) <- paste0("VV", rep(orbits, 2), "_", rep(c("pre", "late"), each = 2))
```

```r
auc <- function(x, y) {
  r <- rank(x)
  n1 <- sum(y)
  (sum(r[y]) - n1 * (n1 + 1) / 2) / (n1 * (length(y) - n1))
}
# USFS Forest Health Protection aerial detection survey damage areas, Alaska Region 10, all years.
# https://www.fs.usda.gov/foresthealth/docs/IDS_Data_for_Download/AK_Region10_AllYears.gdb.zip
con90 <- terra::project(terra::crop(conifer,
                                    terra::project(terra::as.polygons(terra::ext(lv),
                                                                      crs = "EPSG:32605"),
                                                   terra::crs(conifer))),
                        lv, method = "average")
surv <- sf::st_read("02.inputs/ids-region10/AK_Region10_AllYears.gdb", quiet = TRUE, query = paste(
  "SELECT SURVEY_YEAR, Shape FROM DAMAGE_AREAS_FLAT_AllYears_AK_Rgn10",
  "WHERE DCA_CODE = 11009 AND SURVEY_YEAR BETWEEN 2017 AND 2024"))
in_surv <- terra::rasterize(terra::vect(sf::st_transform(surv, 32605)), lv, field = 1,
                            background = 0)
land <- na.omit(data.frame(sev = terra::values(terra::resample(sev, lv, method = "near"))[, 1],
                           terra::values(lv), conifer = terra::values(con90)[, 1],
                           survey = terra::values(in_surv)[, 1]))
land$class <- ifelse(land$sev >= 0.01, "dead",
                     ifelse(land$sev == 0 & land$conifer >= 5, "alive", NA))
lab_l <- !is.na(land$class)
dead_l <- land$class == "dead"
forest_l <- land$conifer >= 5
land_auc <- sapply(
  c("VV65", "VV131"),
  function(b) c(level = auc(land[[paste0(b, "_pre")]][lab_l], dead_l[lab_l]),
                change = auc((land[[paste0(b, "_late")]] - land[[paste0(b, "_pre")]])[lab_l],
                             dead_l[lab_l]),
                rho = cor(land[[paste0(b, "_pre")]][forest_l], land$sev[forest_l],
                          method = "spearman"),
                rho_p = suppressWarnings(cor.test(land[[paste0(b, "_pre")]][forest_l],
                                                  land$sev[forest_l], method = "spearman",
                                                  exact = FALSE))$p.value,
                survey = auc(land[[paste0(b, "_pre")]][forest_l], land$survey[forest_l] == 1)))
write.csv(land_auc, "03.outputs/landscape_auc.csv")
land_bins <- with(land[forest_l, ],
                  tapply(VV131_pre,
                         cut(sev, c(-1, 0, 0.01, 0.02, 0.05, 0.1, 1),
                             c("0", "0 to 0.01", "0.01 to 0.02", "0.02 to 0.05", "0.05 to 0.1",
                               "0.1 to 1")),
                         mean))
```

## Height and L-band

```r
# USGS 3D Elevation Program 10 m terrain, the Alaska 5 m interferometric radar terrain model
# resampled, Earth Engine USGS/3DEP/10m_collection.
# https://developers.google.com/earth-engine/datasets/catalog/USGS_3DEP_10m_collection
# Copernicus GLO-30 surface model, Earth Engine COPERNICUS/DEM/GLO30_2024_1.
# https://developers.google.com/earth-engine/datasets/catalog/COPERNICUS_DEM_GLO30_2024_1
# ArcticDEM version 4 surface model mosaic at 2 m, Earth Engine UMN/PGC/ArcticDEM/V4/2m_mosaic.
# https://developers.google.com/earth-engine/datasets/catalog/UMN_PGC_ArcticDEM_V4_2m_mosaic
# JAXA ALOS PALSAR and PALSAR-2 yearly mosaics at 25 m, Earth Engine JAXA/ALOS/PALSAR/YEARLY/SAR.
# https://developers.google.com/earth-engine/datasets/catalog/JAXA_ALOS_PALSAR_YEARLY_SAR
struct_tif <- "02.inputs/derived/landscape_structure.tif"
if (!file.exists(struct_tif)) {
  at <- function(img, m) img$setDefaultProjection("EPSG:32605", NULL, m)$
    reduceResolution(ee$Reducer$mean(), maxPixels = 1024L)
  gamma0 <- function(img) img$select(c("HH", "HV"))$pow(2)$multiply(10^-8.3)$
    updateMask(img$select("qa")$eq(255))
  lband <- function(y1, y2, e) ee$ImageCollection("JAXA/ALOS/PALSAR/YEARLY/SAR")$
    filterDate(paste0(y1, "-01-01"), paste0(y2, "-12-31"))$map(gamma0)$mean()$
    rename(paste0(c("HH", "HV"), "_", e))
  img <- ee$Image$cat(list(
    at(ee$ImageCollection("USGS/3DEP/10m_collection")$mosaic()$select("elevation")$rename("dtm"),
       10),
    at(ee$ImageCollection("COPERNICUS/DEM/GLO30_2024_1")$mosaic()$select("DEM")$rename("glo"), 30),
    at(ee$Image("UMN/PGC/ArcticDEM/V4/2m_mosaic")$select("elevation")$rename("arctic"), 10),
    at(lband(2015, 2016, "pre"), 25), at(lband(2019, 2020, "late"), 25)))
  e <- as.vector(terra::ext(sev))
  rows <- split(seq_len(nrow(sev)), ceiling(seq_len(nrow(sev)) / 60))
  tile_dir <- "02.inputs/derived/landscape_tiles"
  dir.create(tile_dir, showWarnings = FALSE)
  for (r in rows) {
    f <- file.path(tile_dir, sprintf("structure_%03d.tif", min(r)))
    if (file.exists(f)) next
    url <- img$getDownloadURL(list(crs = "EPSG:32605",
                                   crs_transform = c(90, 0, e[1], 0, -90, e[4] - (min(r) - 1) * 90),
                                   dimensions = c(ncol(sev), length(r)), format = "GEO_TIFF",
                                   filePerBand = FALSE))
    for (attempt in 1:4) if (inherits(try(download.file(url, f, mode = "wb", quiet = TRUE),
                                          silent = TRUE),
                                      "try-error")) {
      unlink(f)
      Sys.sleep(30)
    } else break
    if (!file.exists(f)) stop("tile ", f, " did not download")
  }
  terra::writeRaster(terra::merge(terra::sprc(lapply(list.files(tile_dir, "^structure_.*\\.tif$",
                                                                full.names = TRUE),
                                                     terra::rast))),
                     struct_tif)
}
st <- terra::rast(struct_tif)
names(st) <- c("dtm", "glo", "arctic", "HH_pre", "HV_pre", "HH_late", "HV_late")
```

```r
sv <- as.data.frame(terra::values(st))[as.integer(rownames(land)), ]
sv$arctic[!is.na(sv$arctic) & sv$arctic <= 0] <- NA
land <- cbind(land, height_glo = sv$glo - sv$dtm, height_arctic = sv$arctic - sv$dtm,
              HV_pre = 10 * log10(sv$HV_pre), HH_pre = 10 * log10(sv$HH_pre),
              HV_change = 10 * log10(sv$HV_late / sv$HV_pre))
auc_ok <- function(x, y) {
  ok <- !is.na(x)
  auc(x[ok], y[ok])
}
struct <- sapply(c("height_glo", "height_arctic", "HV_pre", "HH_pre", "HV_change", "VV65_pre",
                   "VV131_pre"),
                 function(v) {
  x <- land[[v]]
  ok <- !is.na(x)
  c(n = sum(ok & lab_l), AUC = auc_ok(x[lab_l], dead_l[lab_l]), dead = mean(x[ok & lab_l & dead_l]),
    alive = mean(x[ok & lab_l & !dead_l]),
    rho_sev = cor(x[ok & forest_l], land$sev[ok & forest_l], method = "spearman"),
    rho_VV65 = cor(x[ok & forest_l], land$VV65_pre[ok & forest_l], method = "spearman"),
    rho_VV131 = cor(x[ok & forest_l], land$VV131_pre[ok & forest_l], method = "spearman"))
})
d <- na.omit(data.frame(y = dead_l[lab_l],
                        land[lab_l, c("height_glo", "HV_pre", "HH_pre", "VV65_pre", "VV131_pre")]))
fit_auc <- function(f) auc(predict(glm(f, family = binomial, data = d)), d$y)
added <- sapply(list(height = y ~ height_glo, c_band = y ~ VV65_pre + VV131_pre,
                     l_band = y ~ HV_pre + HH_pre,
                     c_band_height = y ~ VV65_pre + VV131_pre + height_glo,
                     l_band_height = y ~ HV_pre + HH_pre + height_glo,
                     all = y ~ VV65_pre + VV131_pre + HV_pre + HH_pre + height_glo),
                fit_auc)
struct_bins <- with(land[forest_l, ],
                    sapply(list(height_glo = height_glo, HV_pre = HV_pre),
                           function(x) tapply(x,
                                              cut(sev, c(-1, 0, 0.01, 0.02, 0.05, 0.1, 1),
                                                  c("0", "0 to 0.01", "0.01 to 0.02",
                                                    "0.02 to 0.05", "0.05 to 0.1", "0.1 to 1")),
                                              mean, na.rm = TRUE)))
write.csv(struct, "03.outputs/landscape_structure.csv")
write.csv(data.frame(fit = names(added), AUC = added, n = nrow(d)),
          "03.outputs/landscape_added.csv", row.names = FALSE)
```

## Forest mask

```r
# LANDFIRE existing vegetation type version 1.4.0, Alaska, 30 m, Earth Engine
# LANDFIRE/Vegetation/EVT/v1_4_0, image AK (row `LANDFIRE/Vegetation/EVT/v1_4_0` of
# 02.inputs/README.md).
# https://developers.google.com/earth-engine/datasets/catalog/LANDFIRE_Vegetation_EVT_v1_4_0
# Copernicus GLO-30 surface model and USGS 3D Elevation Program 10 m terrain, Earth Engine
# COPERNICUS/DEM/GLO30_2024_1 and USGS/3DEP/10m_collection.
# https://developers.google.com/earth-engine/datasets/catalog/COPERNICUS_DEM_GLO30_2024_1 and
# https://developers.google.com/earth-engine/datasets/catalog/USGS_3DEP_10m_collection
# ABoVE conifer top cover 2020, the asset `con_asset` of the conifer-statewide chunk above.
# the LANDFIRE classes whose NatureServe descriptions of 2013 name white, Lutz or Sitka spruce as
# dominant or a named component, white or Lutz first, then Sitka, then mixed
host_codes <- c(3600L, 3601L, 3603L, 3677L, 3679L, 3644L, 3654L, 3602L, 3606L, 3646L, 3648L, 3650L,
                3678L, 3780L, 3789L)
delayedAssign("mask_rules", list(
  conifer = ee$Image(con_asset)$gte(5),
  glo = ee$ImageCollection("COPERNICUS/DEM/GLO30_2024_1")$mosaic()$select("DEM")$
    subtract(ee$ImageCollection("USGS/3DEP/10m_collection")$mosaic()$select("elevation"))$gte(5),
  landfire = ee$ImageCollection("LANDFIRE/Vegetation/EVT/v1_4_0")$
    filter(ee$Filter$eq("system:index", "AK"))$first()$select("EVT")$
    remap(as.list(host_codes), as.list(rep(1L, length(host_codes))), 0L)))
mask_names <- c("conifer", "glo", "landfire")
share_img <- function(crs, max = 256L, res = 10)
  ee$Image$cat(unname(Map(function(b, n) b$unmask(0)$rename(n), mask_rules, names(mask_rules))))$
    setDefaultProjection(crs, NULL, res)$reduceResolution(ee$Reducer$mean(), maxPixels = max)
mask_tif <- "02.inputs/derived/landscape_mask.tif"
if (!file.exists(mask_tif)) {
  img <- share_img("EPSG:32605")
  e <- as.vector(terra::ext(sev))
  rows <- split(seq_len(nrow(sev)), ceiling(seq_len(nrow(sev)) / 60))
  tile_dir <- "02.inputs/derived/landscape_tiles"
  for (r in rows) {
    f <- file.path(tile_dir, sprintf("mask_%03d.tif", min(r)))
    if (file.exists(f)) next
    url <- img$getDownloadURL(list(crs = "EPSG:32605",
                                   crs_transform = c(90, 0, e[1], 0, -90, e[4] - (min(r) - 1) * 90),
                                   dimensions = c(ncol(sev), length(r)), format = "GEO_TIFF",
                                   filePerBand = FALSE))
    for (attempt in 1:4) if (inherits(try(download.file(url, f, mode = "wb", quiet = TRUE),
                                          silent = TRUE),
                                      "try-error")) {
      unlink(f)
      Sys.sleep(30)
    } else break
    if (!file.exists(f)) stop("tile ", f, " did not download")
  }
  terra::writeRaster(terra::merge(terra::sprc(lapply(list.files(tile_dir, "^mask_.*\\.tif$",
                                                                full.names = TRUE),
                                                     terra::rast))),
                     mask_tif)
}
mk <- terra::rast(mask_tif)
names(mk) <- mask_names
mv <- as.data.frame(terra::values(mk))[as.integer(rownames(land)), ]
mv[is.na(mv)] <- 0
forest_mask <- t(sapply(mv,
                        function(s) c(dead = mean(s[lab_l & dead_l] > 0),
                                      living = mean(s[lab_l & !dead_l] > 0),
                                      dead_half = mean(s[lab_l & dead_l] >= 0.5),
                                      living_half = mean(s[lab_l & !dead_l] >= 0.5))))
write.csv(forest_mask, "03.outputs/forest_mask_strip.csv")
```

## Angle slope

```r
# Sentinel-1 GRD and the ABoVE conifer top cover 2020, read above; US Census TIGER/Line 2018 state
# boundaries, Earth Engine TIGER/2018/States (row `TIGER/2018/States` of 02.inputs/README.md).
# https://developers.google.com/earth-engine/datasets/catalog/TIGER_2018_States
angle_csv <- "03.outputs/statewide_angle.csv"
delayedAssign(
  "ak", ee$FeatureCollection("TIGER/2018/States")$filter(ee$Filter$eq("NAME", "Alaska"))$geometry())
delayedAssign("ak_box", ee$Geometry$Rectangle(c(-170, 54, -129, 71.5), "EPSG:4326", FALSE))
delayedAssign("forest30", mask_rules$conifer)
delayedAssign("s1_pre", s1_all$filterBounds(ak)$filterDate("2014-10-01", "2017-01-01"))
if (!file.exists(angle_csv)) {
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
  write.csv(data.frame(fits, slope_median = median(fits$scale, na.rm = TRUE)), angle_csv,
            row.names = FALSE)
}
angle_fit <- read.csv(angle_csv)
angle_slope <- angle_fit$slope_median[1]
```

The median slope was -0.0031 dB per degree, from 92 of the 150 scenes ([`statewide_angle.csv`](../03.outputs/statewide_angle.csv)).

## Mean backscatter

```r
task_csv <- "03.outputs/statewide_task.csv"
asset_id <- file.path(asset_root, "spruce_susceptibility_alaska_90m_v4")
norm_vv <- function(img) flatten(img, "VV")$rename("VV")$
  subtract(img$select("angle")$subtract(38)$multiply(angle_slope))$rename("VV")
lin <- function(img) ee$Image$constant(10)$pow(img$divide(10))$rename("VV")
delayedAssign("pre_vv", s1_pre$map(norm_vv))
delayedAssign("pooled_lin",
              pre_vv$map(lin)$reduce(ee$Reducer$mean()$combine(ee$Reducer$count(),
                                                               sharedInputs = TRUE)))
delayedAssign("pooled_s1",
              ee$Image$cat(list(pooled_lin$select("VV_mean")$log10()$multiply(10)$rename("VV"),
                                pooled_lin$select("VV_count")$rename("scenes"))))
at90 <- function(img, crs = "EPSG:3338") img$setDefaultProjection(crs, NULL, 10)$
  reduceResolution(ee$Reducer$mean(), maxPixels = 256L)
delayedAssign("forest_map30", mask_rules$conifer$unmask(
  mask_rules$landfire$updateMask(ee$Image$pixelLonLat()$select("longitude")$lt(-141)), FALSE))
pooled_image <- function(crs = "EPSG:3338") {
  s <- at90(forest_map30$unmask(0)$rename("forest"), crs)
  ee$Image$cat(list(pooled_s1, s))$updateMask(s$select("forest")$gt(0))
}
delayedAssign("pooled", pooled_image())
if (!file.exists(task_csv)) {
  task <- ee$batch$Export$image$toAsset(image = pooled$multiply(100)$round()$toInt16(),
                                        description = "spruce_susceptibility_alaska_90m_v4",
                                        assetId = asset_id, region = ak_box, crs = "EPSG:3338",
                                        crsTransform = list(90, 0, 0, 0, -90, 0), maxPixels = 1e10,
                                        pyramidingPolicy = list(.default = "mean"), shardSize = 64L)
  task$start()
  write.csv(data.frame(task = task$id, asset = asset_id,
                       started = format(Sys.time(), "%Y-%m-%d %H:%M")),
            task_csv, row.names = FALSE)
}
```

Public asset, `projects/srmurphy/assets/sbsa/sbsa_90m_v1`.

## Threshold

```r
pooled_tif <- "02.inputs/derived/landscape_s1_pooled.tif"
if (!file.exists(pooled_tif)) {
  img <- pooled_image("EPSG:32605")
  e <- as.vector(terra::ext(sev))
  rows <- split(seq_len(nrow(sev)), ceiling(seq_len(nrow(sev)) / 10))
  tile_dir <- "02.inputs/derived/landscape_tiles"
  dir.create(tile_dir, showWarnings = FALSE)
  for (r in rows) {
    f <- file.path(tile_dir, sprintf("pooled_%03d.tif", min(r)))
    if (file.exists(f)) next
    for (attempt in 1:6) {
      ok <- !inherits(try({
        url <- img$getDownloadURL(list(crs = "EPSG:32605",
                                       crs_transform = c(90, 0, e[1], 0, -90,
                                                         e[4] - (min(r) - 1) * 90),
                                       dimensions = c(ncol(sev), length(r)), format = "GEO_TIFF",
                                       filePerBand = FALSE))
        download.file(url, f, mode = "wb", quiet = TRUE)
      }, silent = TRUE), "try-error")
      if (ok) break
      unlink(f)
      Sys.sleep(30)
    }
    if (!file.exists(f)) stop("tile ", f, " did not download")
  }
  terra::writeRaster(terra::merge(terra::sprc(lapply(list.files(tile_dir, "^pooled_.*\\.tif$",
                                                                full.names = TRUE),
                                                     terra::rast))),
                     pooled_tif)
}
pl <- terra::rast(pooled_tif)
names(pl) <- c("VV_pooled", "scenes", "forest")
pl$VV_pooled <- terra::ifel(pl$forest == 0 | pl$scenes == 0, NA, pl$VV_pooled)
pv <- as.data.frame(terra::values(pl))[as.integer(rownames(land)), ]
land$VV_pooled <- pv$VV_pooled
land$scenes <- pv$scenes
youden <- function(x, y) {
  ok <- !is.na(x)
  x <- x[ok]
  y <- y[ok]
  th <- sort(unique(round(x, 2)))
  j <- sapply(th, function(t) mean(x[y] >= t) + mean(x[!y] < t) - 1)
  th[which.max(j)]
}
pooled_strip <- c(n = sum(lab_l & !is.na(land$VV_pooled)),
                  AUC = auc_ok(land$VV_pooled[lab_l], dead_l[lab_l]),
                  AUC_survey = auc_ok(land$VV_pooled[forest_l], land$survey[forest_l] == 1),
                  dead = mean(land$VV_pooled[lab_l & dead_l], na.rm = TRUE),
                  alive = mean(land$VV_pooled[lab_l & !dead_l], na.rm = TRUE),
                  scenes = median(land$scenes[forest_l], na.rm = TRUE),
                  rho_glo = cor(land$VV_pooled[forest_l], land$height_glo[forest_l],
                                method = "spearman", use = "complete.obs"),
                  rho_arctic = cor(land$VV_pooled[forest_l], land$height_arctic[forest_l],
                                   method = "spearman", use = "complete.obs"),
                  thr_VV = youden(land$VV_pooled[lab_l], dead_l[lab_l]))
pooled_strip["sens_VV"] <- mean(land$VV_pooled[lab_l & dead_l] >= pooled_strip["thr_VV"],
                                na.rm = TRUE)
pooled_strip["spec_VV"] <- mean(land$VV_pooled[lab_l & !dead_l] < pooled_strip["thr_VV"],
                                na.rm = TRUE)
pooled_strip["n_dead"] <- sum(lab_l & dead_l & !is.na(land$VV_pooled))
pooled_strip["n_alive"] <- sum(lab_l & !dead_l & !is.na(land$VV_pooled))
pooled_strip["acc_VV"] <- mean((land$VV_pooled[lab_l] >= pooled_strip["thr_VV"]) == dead_l[lab_l],
                               na.rm = TRUE)
write.csv(data.frame(t(pooled_strip)), "03.outputs/statewide_strip.csv", row.names = FALSE)
```

On 40 922 labelled cells, the threshold was -8.24 dB and the area under the curve was 0.87 ([`statewide_strip.csv`](../03.outputs/statewide_strip.csv)).

## Sensor diagnostics

```r
diag_csv <- c(sep = "03.outputs/diagnostics_separability.csv",
              fit = "03.outputs/diagnostics_fit.csv")
M_index <- function(x, y) abs(mean(x[y]) - mean(x[!y])) / (sd(x[y]) + sd(x[!y]))
stars <- function(p) ifelse(is.na(p), "",
                            ifelse(p <= 0.0001, "****",
                                   ifelse(p <= 0.001, "***",
                                          ifelse(p <= 0.01, "**", ifelse(p <= 0.05, "*", "")))))
confusion <- function(hit, y) {
  tp <- sum(hit & y)
  fp <- sum(hit & !y)
  fn <- sum(!hit & y)
  tn <- sum(!hit & !y)
  n <- length(y)
  po <- (tp + tn) / n
  pe <- ((tp + fp) * (tp + fn) + (fn + tn) * (fp + tn)) / n^2
  ci <- binom.test(tp + tn, n)$conf.int
  c(kappa = (po - pe) / (1 - pe), com_dead = fp / (tp + fp), com_living = fn / (fn + tn),
    om_dead = fn / (tp + fn), om_living = fp / (fp + tn), OA = po, OA_lo = ci[1], OA_hi = ci[2])
}
score_source <- function(x, y, thr = NULL, M = TRUE) {
  ok <- !is.na(x)
  x <- x[ok]
  y <- y[ok]
  if (is.null(thr)) thr <- youden(x, y)
  ci <- as.numeric(pROC::ci.auc(pROC::roc(as.integer(y), x, quiet = TRUE, direction = "<"),
                                method = "delong"))
  c(dead = sum(y), living = sum(!y), M = if (M) M_index(x, y) else NA,
    p_M = if (M) wilcox.test(x[y], x[!y])$p.value else NA, AUC = ci[2], AUC_lo = ci[1],
    AUC_hi = ci[3], thr = thr, confusion(x >= thr, y))
}
strip_sources <- c(VV_pooled = "Sentinel-1 VV, statewide product",
                   VV65_pre = "Sentinel-1 VV, ascending orbit 65",
                   VV131_pre = "Sentinel-1 VV, descending orbit 131",
                   height_glo = "GLO-30 surface minus terrain",
                   height_arctic = "ArcticDEM surface minus terrain", HV_pre = "PALSAR L-band HV",
                   HH_pre = "PALSAR L-band HH")
if (!all(file.exists(diag_csv)) ||
    any(file.mtime(diag_csv) < max(file.mtime(c(spred_csv, strain_csv))))) {
  spt <- read.csv(strain_csv, colClasses = c(roi = "character"))
  spt$label <- ifelse(spt$dead >= 0.01, TRUE, ifelse(spt$dead == 0 & spt$conifer >= 5, FALSE, NA))
  net_te <- sp[sp$design == "VV_2014" & sp$set == "training" & !is.na(sp$label), ]
  net_te <- net_te[order(net_te$stand), ]
  net_tr <- spt[spt$design == "VV_2014" & !is.na(spt$label), ]
  sep <- rbind(t(sapply(names(strip_sources),
                        function(v) score_source(land[[v]][lab_l], dead_l[lab_l]))),
               network = score_source(net_te$p_dead, net_te$label, thr = 0.5, M = FALSE))
  write.csv(data.frame(source = c(strip_sources, "Temp network, blind crown folds"),
                       label = c(rep("Severity map", length(strip_sources)), "Crown labels"), sep,
                       row.names = NULL),
            diag_csv["sep"], row.names = FALSE)
  dd <- na.omit(data.frame(cell = as.integer(rownames(land))[lab_l], y = dead_l[lab_l],
                           land[lab_l,
                                c("VV_pooled", "VV65_pre", "VV131_pre", "height_glo", "HV_pre",
                                  "HH_pre")]))
  xy <- terra::xyFromCell(lv, dd$cell)
  lw <- spdep::nb2listw(spdep::knn2nb(spdep::knearneigh(xy, k = 8)))
  set.seed(20261018)
  ac <- blockCV::cv_spatial_autocor(r = c(pl$VV_pooled, lv$VV65_pre, lv$VV131_pre, st$glo - st$dtm,
                                          10 * log10(st$HV_pre)),
                                    num_sample = 5000L, plot = FALSE, progress = FALSE)
  blk <- min(max(ac$range, 1000), 15000)
  fd <- blockCV::cv_spatial(x = sf::st_as_sf(data.frame(xy), coords = c("x", "y"), crs = 32605),
                            k = 5L, size = blk, selection = "random", seed = 20261018,
                            progress = FALSE, report = FALSE, plot = FALSE)$folds_ids
  fit_diag <- function(f, data, folds) {
    m <- glm(f, family = binomial, data = data)
    p <- fitted(m)
    y <- data$y
    e <- y - p
    n <- nrow(data)
    r2 <- (1 - exp((m$deviance - m$null.deviance) / n)) / (1 - exp(-m$null.deviance / n))
    p_lr <- pchisq(m$null.deviance - m$deviance, m$df.null - m$df.residual, lower.tail = FALSE)
    grp <- cut(p, unique(quantile(p, seq(0, 1, length.out = 11))), include.lowest = TRUE)
    o <- tapply(y, grp, sum)
    ex <- tapply(p, grp, sum)
    ng <- tapply(p, grp, length)
    hl <- sum((o - ex)^2 / (ex * (1 - ex / ng)))
    mi <- spdep::moran.test(e, lw, randomisation = TRUE)
    cv <- lapply(sort(unique(folds)), function(k) {
      mk <- glm(f, family = binomial, data = data[folds != k, ])
      pk <- predict(mk, data[folds == k, ], type = "response")
      list(train = sqrt(mean((data$y[folds != k] - fitted(mk))^2)),
           test = sqrt(mean((data$y[folds == k] - pk)^2)), p = pk, y = data$y[folds == k])
    })
    tr <- mean(sapply(cv, `[[`, "train"))
    te <- mean(sapply(cv, `[[`, "test"))
    pt <- unlist(lapply(cv, `[[`, "p"))
    yt <- unlist(lapply(cv, `[[`, "y"))
    c(R2 = r2, p_R2 = p_lr, HL = hl, p_HL = pchisq(hl, nlevels(grp) - 2, lower.tail = FALSE),
      Brier = mean(e^2), RMSE = sqrt(mean(e^2)), rRMSE = 100 * sqrt(mean(e^2)) / mean(y),
      MAE = mean(abs(e)), RMSE_train = tr, RMSE_test = te, ratio = te / tr,
      U_bias = (mean(pt) - mean(yt))^2 / mean((pt - yt)^2), I = unname(mi$estimate[1]),
      p_I = mi$p.value, DW = sum(diff(e)^2) / sum(e^2))
  }
  fit_forms <- list("Sentinel-1 VV, statewide product" = y ~ VV_pooled,
                    "Sentinel-1 VV, ascending orbit 65" = y ~ VV65_pre,
                    "Sentinel-1 VV, descending orbit 131" = y ~ VV131_pre,
                    "GLO-30 surface minus terrain" = y ~ height_glo,
                    "PALSAR L-band HV" = y ~ HV_pre,
                    "Two C-band orbits" = y ~ VV65_pre + VV131_pre,
                    "L-band HV and HH" = y ~ HV_pre + HH_pre,
                    "C-band and height" = y ~ VV65_pre + VV131_pre + height_glo,
                    "L-band and height" = y ~ HV_pre + HH_pre + height_glo,
                    "All five sources" = y ~ VV65_pre + VV131_pre + HV_pre + HH_pre + height_glo)
  net_fold <- sapply(1:5, function(f) {
    c(train = sqrt(mean((net_tr$label[net_tr$fold_model == f] -
                           net_tr$p_dead[net_tr$fold_model == f])^2)),
      test = sqrt(mean((net_te$label[net_te$fold == f] - net_te$p_dead[net_te$fold == f])^2)))
  })
  e_net <- net_te$label - net_te$p_dead
  mi_net <- spdep::moran.test(e_net,
                              as.matrix(stands[match(net_te$stand, stands$stand), c("x", "y")]) |>
                                spdep::knearneigh(k = 8) |> spdep::knn2nb() |> spdep::nb2listw(),
                              randomisation = TRUE)
  net_fit <- c(R2 = NA, p_R2 = NA, HL = NA, p_HL = NA, Brier = mean(e_net^2),
               RMSE = sqrt(mean(e_net^2)), rRMSE = 100 * sqrt(mean(e_net^2)) / mean(net_te$label),
               MAE = mean(abs(e_net)), RMSE_train = mean(net_fold["train", ]),
               RMSE_test = mean(net_fold["test", ]),
               ratio = mean(net_fold["test", ]) / mean(net_fold["train", ]),
               U_bias = (mean(net_te$p_dead) - mean(net_te$label))^2 / mean(e_net^2),
               I = unname(mi_net$estimate[1]), p_I = mi_net$p.value,
               DW = sum(diff(e_net)^2) / sum(e_net^2))
  write.csv(data.frame(model = c(names(fit_forms), "Temp network, blind crown folds"),
                       n = c(rep(nrow(dd), length(fit_forms)), nrow(net_te)),
                       rbind(t(sapply(fit_forms, fit_diag, data = dd, folds = fd)), net_fit),
                       range_m = ac$range, block_m = blk, row.names = NULL),
            diag_csv["fit"], row.names = FALSE)
}
diag_sep <- read.csv(diag_csv["sep"])
diag_fit <- read.csv(diag_csv["fit"])
diag_sep$source <- sub("^Temporal network.*", "Temp network, blind crown folds", diag_sep$source)
diag_fit$model <- sub("^Temporal network.*", "Temp network, blind crown folds", diag_fit$model)
dsev <- diag_sep[diag_sep$label == "Severity map", ]
dnet_sep <- diag_sep[diag_sep$label == "Crown labels", ]
dfit <- diag_fit[!is.na(diag_fit$R2), ]
dnet_fit <- diag_fit[is.na(diag_fit$R2), ]
src_short <- c("Sentinel-1 VV, statewide product" = "the Sentinel-1 product",
               "Sentinel-1 VV, ascending orbit 65" = "Sentinel-1 orbit 65",
               "Sentinel-1 VV, descending orbit 131" = "Sentinel-1 orbit 131",
               "GLO-30 surface minus terrain" = "the GLO-30 height",
               "ArcticDEM surface minus terrain" = "the ArcticDEM height",
               "PALSAR L-band HV" = "PALSAR HV", "PALSAR L-band HH" = "PALSAR HH",
               "Sentinel-2 red summer 2016" = "Sentinel-2 red",
               "Sentinel-2 NDVI summer 2016" = "Sentinel-2 NDVI")
```

**Table 6.** Separability (M), area under the curve (AUC) and logistic fit of each sensor, with Nagelkerke’s R², root mean square error (RMSE), mean absolute error (MAE) and residual autocorrelation (Moran’s I).

| Sensor | M | AUC | Overall accuracy (%) | R² | RMSE | MAE | Moran's I |
|---|---|---|---|---|---|---|---|
| Sentinel-1 VV, statewide map | 0.82 | 0.87 | 87 | 0.48 | 0.27 | 0.16 | 0.43 |
| Sentinel-1 VV, ascending orbit 65 | 0.83 | 0.87 | 87 | 0.50 | 0.27 | 0.15 | 0.43 |
| Sentinel-1 VV, descending orbit 131 | 0.68 | 0.84 | 86 | 0.37 | 0.30 | 0.18 | 0.43 |
| PALSAR-2 L-band HV | 0.84 | 0.86 | 86 | 0.46 | 0.28 | 0.16 | 0.35 |
| PALSAR-2 L-band HH | 0.65 | 0.82 | 86 |  |  |  |  |
| Sentinel-2 red | 0.95 | 0.91 | 85 |  |  |  |  |
| Sentinel-2 NDVI | 0.64 | 0.88 | 77 |  |  |  |  |

## Sentinel-2 comparison

```r
# Harmonized Sentinel-2 MSI Level-1C top-of-atmosphere reflectance, Earth Engine
# COPERNICUS/S2_HARMONIZED.
# https://developers.google.com/earth-engine/datasets/catalog/COPERNICUS_S2_HARMONIZED
# Harmonized Sentinel-2 MSI Level-2A surface reflectance, Earth Engine COPERNICUS/S2_SR_HARMONIZED,
# the one summer date of 2016 over the strip.
# https://developers.google.com/earth-engine/datasets/catalog/COPERNICUS_S2_SR_HARMONIZED
# Cloud Score+ for Sentinel-2, Earth Engine GOOGLE/CLOUD_SCORE_PLUS/V1/S2_HARMONIZED, CC BY 4.0.
# https://developers.google.com/earth-engine/datasets/catalog/GOOGLE_CLOUD_SCORE_PLUS_V1_S2_HARMONIZED
s2_tif <- "02.inputs/derived/landscape_s2_2016.tif"
s2_csv <- "03.outputs/optical_strip.csv"
s2_src <- c("B3", "B4", "B8A", "B11", "B12", "NDVI", "NDMI", "NDI", "TCG", "TCW")
delayedAssign("cs_plus", ee$ImageCollection("GOOGLE/CLOUD_SCORE_PLUS/V1/S2_HARMONIZED"))
s2_index <- function(img) {
  r <- img$select(c("B2", "B3", "B4", "B8A", "B11", "B12"))$multiply(1e-4)
  nd <- function(a, b, n) r$normalizedDifference(c(a, b))$rename(n)
  tc <- function(w, n) r$multiply(ee$Image$constant(w))$reduce(ee$Reducer$sum())$rename(n)
  ee$Image$cat(list(r$select(c("B3", "B4", "B8A", "B11", "B12")), nd("B8A", "B4", "NDVI"),
                    nd("B8A", "B11", "NDMI"), nd("B12", "B8A", "NDI"),
                    tc(c(-0.2941, -0.243, -0.5424, 0.7276, 0.0713, -0.1608), "TCG"),
                    tc(c(0.1511, 0.1973, 0.3283, 0.3407, -0.7117, -0.4559), "TCW")))$
  updateMask(img$select("cs_cdf")$gte(0.60))
}
by_day <- function(col, fun = s2_index) {
  days <- unique(substr(unlist(col$aggregate_array("system:index")$getInfo()), 1, 8))
  ee$ImageCollection(lapply(days, function(d) {
    d0 <- as.Date(d, "%Y%m%d")
    col$filterDate(as.character(d0), as.character(d0 + 1))$map(fun)$mosaic()
  }))
}
if (!file.exists(s2_tif)) {
  e <- as.vector(terra::ext(sev))
  strip_ee <- ee$Geometry$Rectangle(as.list(unname(e[c(1, 3, 2, 4)])), "EPSG:32605", FALSE)
  toa <- by_day(ee$ImageCollection("COPERNICUS/S2_HARMONIZED")$filterBounds(strip_ee)$
                  filterDate("2016-06-23", "2016-09-01")$linkCollection(cs_plus, list("cs_cdf")))
  sr <- ee$Image(by_day(ee$ImageCollection("COPERNICUS/S2_SR_HARMONIZED")$filterBounds(strip_ee)$
                          filterDate("2016-08-31", "2016-09-01")$
                          linkCollection(cs_plus, list("cs_cdf")))$first())
  img <- at90(ee$Image$cat(list(toa$mean(), toa$select("B12")$count()$rename("n_clear"),
                                sr$rename(paste0(s2_src, "_sr")))),
              "EPSG:32605")$unmask(-9999)$toFloat()
  rows <- split(seq_len(nrow(sev)), ceiling(seq_len(nrow(sev)) / 10))
  tile_dir <- "02.inputs/derived/landscape_tiles"
  dir.create(tile_dir, showWarnings = FALSE)
  for (r in rows) {
    f <- file.path(tile_dir, sprintf("s2_2016_%03d.tif", min(r)))
    if (file.exists(f)) next
    for (attempt in 1:6) {
      ok <- !inherits(try({
        url <- img$getDownloadURL(list(crs = "EPSG:32605",
                                       crs_transform = c(90, 0, e[1], 0, -90,
                                                         e[4] - (min(r) - 1) * 90),
                                       dimensions = c(ncol(sev), length(r)), format = "GEO_TIFF",
                                       filePerBand = FALSE))
        download.file(url, f, mode = "wb", quiet = TRUE)
      }, silent = TRUE), "try-error")
      if (ok) break
      unlink(f)
      Sys.sleep(30)
    }
    if (!file.exists(f)) stop("tile ", f, " did not download")
  }
  terra::writeRaster(terra::merge(terra::sprc(lapply(list.files(tile_dir, "^s2_2016_.*\\.tif$",
                                                                full.names = TRUE),
                                                     terra::rast))),
                     s2_tif)
}
s2r <- terra::rast(s2_tif)
names(s2r) <- c(s2_src, "n_clear", paste0(s2_src, "_sr"))
s2v <- as.data.frame(terra::values(s2r))[as.integer(rownames(land)), ]
s2v[] <- lapply(s2v, function(v) {
  v[which(v <= -9998)] <- NA
  v
})
if (!file.exists(s2_csv)) {
  score_opt <- function(x, keep, k = 100) {
    ok <- keep & !is.na(x)
    y <- dead_l[ok]
    x <- x[ok]
    dir <- sign(median(x[y]) - median(x[!y]))
    if (dir == 0) dir <- 1
    s <- score_source(k * dir * x, y)
    c(dir = dir, AUC_native = auc_ok(x, y), s, thr_native = unname(s["thr"]) * dir / k,
      correct_dead = 1 - unname(s["om_dead"]), correct_living = 1 - unname(s["om_living"]),
      clear_days = median(s2v$n_clear[ok]))
  }
  roc_on <- function(x, keep) {
    d <- sign(median(x[keep & dead_l]) - median(x[keep & !dead_l]))
    pROC::roc(as.integer(dead_l[keep]), d * x[keep], quiet = TRUE, direction = "<")
  }
  paired <- function(v, keep) {
    t <- pROC::roc.test(roc_on(land$VV_pooled, keep), roc_on(s2v[[v]], keep), method = "delong",
                        paired = TRUE)
    c(D = unname(t$statistic), p = t$p.value)
  }
  keep_toa <- lab_l & !is.na(land$VV_pooled) & !is.na(s2v$B12)
  keep_sr <- lab_l & !is.na(land$VV_pooled) & !is.na(s2v$B12_sr)
  res_s2 <- rbind(data.frame(product = "Sentinel-1 VV, statewide product", source = "VV_pooled",
                             t(score_opt(land$VV_pooled, keep_toa, k = 1)), D = NA, p = NA),
                  data.frame(product = "Sentinel-2 L1C, mean of 23 June to 31 August 2016",
                             source = s2_src,
                             t(sapply(s2_src, function(v) score_opt(s2v[[v]], keep_toa))),
                             t(sapply(s2_src, paired, keep = keep_toa))),
                  data.frame(product = "Sentinel-1 VV, statewide product", source = "VV_pooled",
                             t(score_opt(land$VV_pooled, keep_sr, k = 1)), D = NA, p = NA),
                  data.frame(product = "Sentinel-2 L2A, 31 August 2016", source = s2_src,
                             t(sapply(paste0(s2_src, "_sr"),
                                      function(v) score_opt(s2v[[v]], keep_sr))),
                             t(sapply(paste0(s2_src, "_sr"), paired, keep = keep_sr))))
  res_s2$p_holm <- p.adjust(res_s2$p, "holm")
  write.csv(res_s2, s2_csv, row.names = FALSE)
}
optical_strip <- read.csv(s2_csv)
o1 <- optical_strip[1:11, ]
rownames(o1) <- o1$source
s2 <- transform(o1[c("B4", "NDVI"), ],
                source = paste("Sentinel-2", c("red", "NDVI"), "summer 2016"),
                label = "Severity map", thr = thr_native)
dsev <- rbind(dsev, s2[names(dsev)])
a2 <- function(r, v = "AUC") sprintf("%.2f", o1[r, v])
d2 <- function(x) sprintf("%.2f", x)
```

## Model comparison

```r
tune_csv <- c(fit = "03.outputs/model_tuning.csv", grid = "03.outputs/model_tuning_grid.csv",
              conf = "03.outputs/model_confusion.csv", cls = "03.outputs/class_statistics.csv")
# The labelled cells of the strip, classed from the Zwieback (2023) severity map, Zenodo
# https://doi.org/10.5281/zenodo.8423568, with the mean backscatter of the map and of each orbit
# local, so that no name below overwrites an object a later chunk reads
if (!all(file.exists(tune_csv))) local({
  md <- na.omit(data.frame(cell = as.integer(rownames(land))[lab_l], d = as.numeric(dead_l[lab_l]),
                           VV65 = land$VV65_pre[lab_l], VV131 = land$VV131_pre[lab_l],
                           VVmap = land$VV_pooled[lab_l]))
  north <- terra::xyFromCell(lv, md$cell)[, 2]
  md$band <- as.integer(cut(north, quantile(north, 0:5 / 5), include.lowest = TRUE))
  md$cls <- factor(ifelse(md$d == 1, "dead", "living"), levels = c("dead", "living"))
  rmse <- function(y, p) sqrt(mean((y - p)^2))
  u_bias <- function(y, p) (mean(p) - mean(y))^2 / mean((p - y)^2)
  fits <- list(logistic = function(tr, par) {
    m <- glm(d ~ VVmap, binomial, tr)
    function(nd) unname(predict(m, nd, type = "response"))
  }, forest = function(tr, par) {
    m <- ranger::ranger(cls ~ VV65 + VV131, tr, probability = TRUE, num.trees = 300,
                        mtry = par$mtry, min.node.size = par$node, seed = 20261125, num.threads = 1)
    function(nd) predict(m, nd, num.threads = 1)$predictions[, "dead"]
  }, svm = function(tr, par) {
    set.seed(20261125)
    m <- e1071::svm(cls ~ VV65 + VV131, tr, kernel = "radial", cost = par$cost, gamma = par$gamma,
                    probability = TRUE)
    function(nd) attr(predict(m, nd, probability = TRUE), "probabilities")[, "dead"]
  }, boost = function(tr, par) {
    x <- function(d) as.matrix(d[, c("VV65", "VV131")])
    set.seed(20261125)
    m <- xgboost::xgb.train(list(objective = "binary:logistic", max_depth = par$depth,
                                 eta = par$eta, nthread = 1),
                            xgboost::xgb.DMatrix(x(tr), label = tr$d), nrounds = par$rounds)
    function(nd) predict(m, xgboost::xgb.DMatrix(x(nd)))
  })
  held_out <- function(fit, data, folds, par,
                       keep = data$cell) do.call(rbind,
                                                 parallel::mclapply(sort(unique(folds)),
                                                                    function(k) {
    tr <- data[folds != k & data$cell %in% keep, ]
    te <- data[folds == k, ]
    f <- fit(tr, par)
    data.frame(fold = k, cell = te$cell, d = te$d, p = f(te), train = rmse(tr$d, f(tr)))
  }, mc.cores = 5L))
  repeated_cv <- function(fit, data, par, k = 10L, reps = 5L) {
    set.seed(20261125)
    mean(sapply(seq_len(reps), function(i) {
      h <- held_out(fit, data, sample(rep(seq_len(k), length.out = nrow(data))), par)
      mean(sapply(split(h, h$fold), function(g) rmse(g$d, g$p)))
    }))
  }
  tune <- function(fit, data, grid) {
    grid$cv_rmse <- sapply(seq_len(nrow(grid)), function(i) repeated_cv(fit, data, grid[i, ]))
    grid
  }
  set.seed(20261125)
  ms <- md[sample(nrow(md), 6000L), ]
  g_forest <- tune(fits$forest, md, expand.grid(mtry = 1:2, node = c(1, 10, 100, 1000, 5000)))
  g_svm <- tune(fits$svm, ms, expand.grid(cost = c(0.01, 0.1, 1, 10), gamma = c(0.01, 0.1, 1)))
  g_boost <- tune(fits$boost, md,
                  expand.grid(depth = c(1, 2, 4), eta = c(0.05, 0.3), rounds = c(50, 200)))
  b_forest <- g_forest[which.min(g_forest$cv_rmse), ]
  b_svm <- g_svm[which.min(g_svm$cv_rmse), ]
  b_boost <- g_boost[which.min(g_boost$cv_rmse), ]
  setting <- c("None",
               sprintf("Minimum node size %s, %d predictor%s a split", b_forest$node, b_forest$mtry,
                       ifelse(b_forest$mtry > 1, "s", "")),
               sprintf("Cost %s, gamma %s", b_svm$cost, b_svm$gamma),
               sprintf("Depth %s, learning rate %s, %s trees", b_boost$depth, b_boost$eta,
                       b_boost$rounds),
               "Minimum node size 1, 1 predictor a split")
  runs <- list("Logistic regression" = list(fits$logistic, md, list(), md$cell),
               "Random forest" = list(fits$forest, md, b_forest, md$cell),
               "Support vector machine" = list(fits$svm, ms, b_svm, ms$cell),
               "Gradient boosting" = list(fits$boost, md, b_boost, md$cell),
               "Random forest, untuned" = list(fits$forest, md, list(mtry = 1, node = 1), md$cell))
  blind <- lapply(runs, function(r) held_out(r[[1]], md, md$band, r[[3]], r[[4]]))
  tab <- do.call(rbind, lapply(names(runs), function(nm) {
    h <- blind[[nm]]
    by_band <- split(h, h$fold)
    te <- sapply(by_band, function(g) rmse(g$d, g$p))
    r <- runs[[nm]]
    full <- rmse(r[[2]]$d, r[[1]](r[[2]], r[[3]])(r[[2]]))
    data.frame(model = nm, n = nrow(h), RMSE_full = full, RMSE_cv = mean(te),
               ratio = mean(te) / full, U_bias = u_bias(h$d, h$p), MAE = mean(abs(h$d - h$p)),
               OA = mean((h$p >= 0.5) == (h$d == 1)), dead_correct = mean(h$p[h$d == 1] >= 0.5),
               living_correct = mean(h$p[h$d == 0] < 0.5))
  }))
  tab$setting <- setting
  counts <- function(hit, y) c(dead_susceptible = sum(hit & y), living_susceptible = sum(hit & !y),
                               dead_not = sum(!hit & y), living_not = sum(!hit & !y))
  conf <- data.frame(classification = c("Threshold map", names(runs)[2:4]),
                     rbind(counts(md$VVmap >= pooled_strip["thr_VV"], md$d == 1),
                           do.call(rbind,
                                   lapply(blind[2:4], function(h) counts(h$p >= 0.5, h$d == 1)))))
  src <- list("Sentinel-1 VV, statewide map" = land$VV_pooled,
              "Sentinel-1 VV, ascending orbit 65" = land$VV65_pre,
              "Sentinel-1 VV, descending orbit 131" = land$VV131_pre,
              "PALSAR-2 L-band HV" = land$HV_pre, "PALSAR-2 L-band HH" = land$HH_pre,
              "Sentinel-2 red" = s2v$B4, "Sentinel-2 NDVI" = s2v$NDVI)
  cls <- do.call(rbind, lapply(names(src), function(nm) {
    x <- src[[nm]]
    ok <- lab_l & !is.na(x) & !is.na(land$VV_pooled)
    a <- x[ok & dead_l]
    b <- x[ok & !dead_l]
    data.frame(sensor = nm, n_dead = length(a), mean_dead = mean(a), sd_dead = sd(a),
               n_living = length(b), mean_living = mean(b), sd_living = sd(b),
               p = wilcox.test(a, b)$p.value)
  }))
  write.csv(tab, tune_csv["fit"], row.names = FALSE)
  write.csv(rbind(data.frame(model = "Random forest",
                             parameter = paste0("mtry ", g_forest$mtry, ", node ", g_forest$node),
                             cv_rmse = g_forest$cv_rmse),
                  data.frame(model = "Support vector machine",
                             parameter = paste0("cost ", g_svm$cost, ", gamma ", g_svm$gamma),
                             cv_rmse = g_svm$cv_rmse),
                  data.frame(model = "Gradient boosting",
                             parameter = paste0("depth ", g_boost$depth, ", eta ", g_boost$eta,
                                                ", rounds ", g_boost$rounds),
                             cv_rmse = g_boost$cv_rmse)),
            tune_csv["grid"], row.names = FALSE)
  write.csv(conf, tune_csv["conf"], row.names = FALSE)
  write.csv(cls, tune_csv["cls"], row.names = FALSE)
})
model_fit <- read.csv(tune_csv["fit"])
model_conf <- read.csv(tune_csv["conf"])
class_stats <- read.csv(tune_csv["cls"])
```

**Table 4.** Mean and standard deviation (SD) of each sensor, including PALSAR-2 L-band radar and the normalized difference vegetation index (NDVI), in attacked and unattacked stands, with radar in decibels (dB) and Wilcoxon rank-sum significance (\* p ≤ 0.05, \*\* p ≤ 0.01, \*\*\* p ≤ 0.001, \*\*\*\* p ≤ 0.0001).

| Sensor | Attacked, M (SD) | Unattacked, M (SD) |
|---|---|---|
| Sentinel-1 VV, statewide map | -7.72 (0.52)\*\*\*\* | -9.08 (1.14) |
| Sentinel-1 VV, ascending orbit 65 | -7.71 (0.58)\*\*\*\* | -9.24 (1.26) |
| Sentinel-1 VV, descending orbit 131 | -7.76 (0.59)\*\*\*\* | -8.92 (1.11) |
| PALSAR-2 L-band HV | -12.83 (1.43)\*\*\*\* | -16.80 (3.27) |
| PALSAR-2 L-band HH | -7.54 (1.14)\*\*\*\* | -9.72 (2.20) |
| Sentinel-2 red | 0.043 (0.007)\*\*\*\* | 0.061 (0.012) |
| Sentinel-2 NDVI | 0.704 (0.054)\*\*\*\* | 0.609 (0.096) |

**Table 5.** Confusion matrices of the threshold map and three models, with user’s (UA) and producer’s (PA) accuracy.

|  | Reference |  |  |  |  |
|---|---|---|---|---|---|
|  |  |  | Attacked | Unattacked | UA (%) |
| Threshold map | Map | Susceptible | 30 219 | 1 488 | 95.3 |
|  |  | Not susceptible | 3 956 | 5 259 | 57.1 |
|  |  | PA (%) | 88.4 | 77.9 |  |
| Random forest | Map | Susceptible | 32 924 | 2 865 | 92.0 |
|  |  | Not susceptible | 1 251 | 3 882 | 75.6 |
|  |  | PA (%) | 96.3 | 57.5 |  |
| Support vector machine | Map | Susceptible | 33 195 | 3 391 | 90.7 |
|  |  | Not susceptible | 980 | 3 356 | 77.4 |
|  |  | PA (%) | 97.1 | 49.7 |  |
| Gradient boosting | Map | Susceptible | 32 972 | 2 889 | 91.9 |
|  |  | Not susceptible | 1 203 | 3 858 | 76.2 |
|  |  | PA (%) | 96.5 | 57.2 |  |

**Table 7.** Model diagnostics, with full and cross-validated root mean square error (RMSE), Theil’s U bias, mean absolute error (MAE), overall accuracy (OA) and producer’s accuracy (PA).

| Model | Hyperparameters | Full RMSE | Cross-validated RMSE | RMSE ratio | Theil's U bias | MAE | OA (%) | PA, attacked (%) | PA, unattacked (%) |
|---|---|---|---|---|---|---|---|---|---|
| Logistic regression | None | 0.275 | 0.280 | 1.02 | 0.0003 | 0.166 | 89.1 | 97.2 | 48.1 |
| Random forest | Minimum node size 1000, 2 predictors a split | 0.259 | 0.273 | 1.05 | 0.0005 | 0.150 | 89.9 | 96.3 | 57.5 |
| Support vector machine | Cost 1, gamma 0.01 | 0.272 | 0.278 | 1.02 | 0.0001 | 0.160 | 89.3 | 97.1 | 49.7 |
| Gradient boosting | Depth 4, learning rate 0.05, 200 trees | 0.261 | 0.273 | 1.05 | 0.0005 | 0.149 | 90.0 | 96.5 | 57.2 |
| Random forest, untuned | Minimum node size 1, 1 predictor a split | 0.104 | 0.289 | 2.78 | 0.0006 | 0.148 | 89.2 | 95.8 | 55.5 |

## Matanuska-Susitna survey

```r
# US Census TIGER/Line 2018 county boundaries, Earth Engine TIGER/2018/Counties, GEOID 02170 the
# Matanuska-Susitna Borough (row `TIGER/2018/Counties` of 02.inputs/README.md).
# https://developers.google.com/earth-engine/datasets/catalog/TIGER_2018_Counties
# USFS Forest Health Protection aerial detection survey, Alaska Region 10, all years, the damage
# areas and the surveyed areas.
# https://www.fs.usda.gov/foresthealth/docs/IDS_Data_for_Download/AK_Region10_AllYears.gdb.zip
# ABoVE conifer top cover 2020 (Macander and Nelson 2022), ORNL DAAC
# https://doi.org/10.3334/ORNLDAAC/2032, read above as `conifer`; it covers nine tenths of the
# borough.
# The height and radar sources are those of the landscape chunks above, USGS 3DEP 10 m terrain,
# Copernicus GLO-30, ArcticDEM version 4, JAXA ALOS PALSAR yearly mosaics 2007 to 2010 and 2015 to
# 2016, and Sentinel-1 GRD.
gdb <- "02.inputs/ids-region10/AK_Region10_AllYears.gdb"
predictor_image <- function(crs = "EPSG:3338") {
  at3 <- function(img, m) img$setDefaultProjection(crs, NULL, m)$
    reduceResolution(ee$Reducer$mean(), maxPixels = 4096L)
  gamma0 <- function(img) img$select(c("HH", "HV"))$pow(2)$multiply(10^-8.3)$
    updateMask(img$select("qa")$eq(255))
  lband <- function(y1, y2, e) ee$ImageCollection("JAXA/ALOS/PALSAR/YEARLY/SAR")$
    filterDate(paste0(y1, "-01-01"), paste0(y2, "-12-31"))$map(gamma0)$mean()$
    rename(paste0(c("HH", "HV"), "_", e))
  vv_pre <- function(o)
    mean_lin(s1_all$filter(ee$Filter$eq("relativeOrbitNumber_start", o))$
               filterDate("2014-10-01", "2017-01-01")$map(function(img) flatten(img, "VV")))$
      rename(paste0("VV", o))
  ee$Image$cat(list(
    at3(ee$ImageCollection("USGS/3DEP/10m_collection")$mosaic()$select("elevation")$rename("dtm"),
        10),
    at3(ee$ImageCollection("COPERNICUS/DEM/GLO30_2024_1")$mosaic()$select("DEM")$rename("glo"), 30),
    at3(ee$Image("UMN/PGC/ArcticDEM/V4/2m_mosaic")$select("elevation")$rename("arctic"), 10),
                    at3(lband(2007, 2010, "2007"), 25), at3(lband(2015, 2016, "2015"), 25),
                    to_db(vv_pre(orbits[1])), to_db(vv_pre(orbits[2]))))
}
pull_cells <- function(smp, prefix, buffer = 0, crs = "EPSG:3338", img = predictor_image(crs)) {
  tile_dir <- "02.inputs/derived/landscape_tiles"
  dir.create(tile_dir, showWarnings = FALSE)
  for (b in split(seq_len(nrow(smp)), ceiling(seq_len(nrow(smp)) / 1000))) {
    f <- file.path(tile_dir, sprintf("%s_%05d.csv", prefix, min(b)))
    if (file.exists(f)) next
    pts <- ee$FeatureCollection(lapply(
      b,
      function(i) list(type = "Feature",
                       geometry = list(type = "Point", coordinates = c(smp$lon[i], smp$lat[i])),
                       properties = list(cell = smp$cell[i]))))
    if (buffer > 0) pts <- pts$map(function(ft) ee$Feature(ft)$buffer(buffer))
    for (attempt in 1:4) {
      z <- try(
        img$reduceRegions(collection = pts,
                          reducer = if (buffer > 0) ee$Reducer$mean() else ee$Reducer$first(),
                          scale = 90, crs = crs, tileScale = 16)$getInfo()$features,
        silent = TRUE)
      if (inherits(z, "try-error")) Sys.sleep(30) else break
    }
    if (inherits(z, "try-error")) stop("batch ", f, " did not return: ", z)
    write.csv(dplyr::bind_rows(lapply(z, function(q) Filter(Negate(is.null), q$properties))), f,
              row.names = FALSE)
  }
  got <- dplyr::bind_rows(lapply(list.files(tile_dir, sprintf("^%s_[0-9]+\\.csv$", prefix),
                                            full.names = TRUE),
                                 read.csv))
  got[match(smp$cell, got$cell), setdiff(names(got), "cell")]
}
region_sample <- function(geoids, csv, img = predictor_image(),
                          prefix = paste0("region_", geoids[1]), n = 20000, reach = 10000,
                          seed = 20261013) {
  if (file.exists(csv)) return(read.csv(csv))
  fc <- ee$FeatureCollection("TIGER/2018/Counties")$
    filter(ee$Filter$inList("GEOID", as.list(geoids)))
  tmp <- tempfile(fileext = ".geojson")
  download.file(fc$getDownloadURL("geojson"), tmp, quiet = TRUE)
  bor <- sf::st_union(sf::st_transform(sf::st_read(tmp, quiet = TRUE), 3338))
  e <- sf::st_bbox(bor)
  r <- terra::rast(terra::ext(floor(e$xmin / 90) * 90, ceiling(e$xmax / 90) * 90,
                              floor(e$ymin / 90) * 90, ceiling(e$ymax / 90) * 90),
                   resolution = 90, crs = "EPSG:3338")
  sb <- sf::st_read(gdb, quiet = TRUE, query = paste(
    "SELECT SURVEY_YEAR, HOST_CODE, PERCENT_MID, Shape FROM DAMAGE_AREAS_FLAT_AllYears_AK_Rgn10",
    "WHERE DCA_CODE = 11009 AND SURVEY_YEAR >= 2014"))
  sb <- sb[lengths(sf::st_intersects(sb,
                                     sf::st_as_sf(terra::as.polygons(terra::ext(r),
                                                                     crs = "EPSG:3338")))) > 0, ]
  ws <- sb[sb$HOST_CODE == 94 & sb$SURVEY_YEAR %in% 2016:2024, ]
  year <- terra::setValues(r, NA_integer_)
  for (y in 2024:2016) year <- terra::rasterize(terra::vect(ws[ws$SURVEY_YEAR == y, ]), year,
                                                field = y, update = TRUE)
  pct <- terra::setValues(r, 0)
  for (p in sort(unique(ws$PERCENT_MID))) pct <- terra::rasterize(
    terra::vect(ws[ws$PERCENT_MID == p, ]), pct, field = p, update = TRUE)
  any_sb <- terra::rasterize(terra::vect(sb), r, field = 1, background = 0)
  fl <- sf::st_read(gdb, quiet = TRUE, query = paste(
    "SELECT SURVEY_YEAR, Shape FROM SURVEYED_AREAS_FLAT_AllYears_AK_Rgn10",
    "WHERE SURVEY_YEAR BETWEEN 2016 AND 2024"))
  flown <- terra::rasterize(terra::vect(fl), r, field = 1, background = 0)
  con <- terra::project(terra::crop(conifer,
                                    terra::project(terra::as.polygons(terra::ext(r),
                                                                      crs = "EPSG:3338"),
                                                   terra::crs(conifer))),
                        r, method = "average")
  inb <- terra::rasterize(terra::vect(bor), r, field = 1, background = 0)
  strip <- terra::rasterize(terra::project(terra::as.polygons(terra::ext(sev), crs = "EPSG:32605"),
                                           "EPSG:3338"),
                            r, field = 1, background = 0)
  ok <- which(terra::values(inb)[, 1] == 1 & terra::values(strip)[, 1] == 0 &
              terra::values(flown)[, 1] == 1 & terra::values(con)[, 1] >= 5)
  v <- data.frame(cell = ok, year = terra::values(year)[ok, 1], pct = terra::values(pct)[ok, 1],
                  marked = terra::values(any_sb)[ok, 1], conifer = terra::values(con)[ok, 1])
  near <- terra::values(terra::distance(terra::rasterize(terra::vect(ws), r, field = 1)))[ok, 1]
  write.csv(data.frame(attacked = sum(!is.na(v$year)),
                       unattacked = sum(v$marked == 0 & near <= reach), cell_km2 = 0.0081),
            sub("\\.csv$", "_population.csv", csv), row.names = FALSE)
  set.seed(seed)
  dead <- v[sample(which(!is.na(v$year)), min(n, sum(!is.na(v$year)))), ]
  dead$dist <- 0
  living <- v[sample(which(v$marked == 0), min(4 * n, sum(v$marked == 0))), ]
  pts <- sf::st_as_sf(data.frame(terra::xyFromCell(r, living$cell)), coords = c("x", "y"),
                      crs = 3338)
  living$dist <- as.numeric(sf::st_distance(pts, ws[sf::st_nearest_feature(pts, ws), ],
                                            by_element = TRUE))
  living <- head(living[living$dist <= reach, ], n)
  smp <- rbind(dead, living)
  smp[, c("x", "y")] <- terra::xyFromCell(r, smp$cell)
  ll <- sf::st_coordinates(sf::st_transform(sf::st_as_sf(smp, coords = c("x", "y"), crs = 3338),
                                            4326))
  smp$lon <- ll[, 1]
  smp$lat <- ll[, 2]
  smp <- smp[order(round(smp$x / 20000), smp$y), ]
  smp <- cbind(smp, pull_cells(smp, prefix, img = img))
  write.csv(smp, csv, row.names = FALSE)
  smp
}
ms <- region_sample("02170", "02.inputs/derived/matsu_sample.csv")
```

```r
ms$dead <- !is.na(ms$year)
ms$arctic[!is.na(ms$arctic) & ms$arctic <= 0] <- NA
ms <- cbind(ms, height_glo = ms$glo - ms$dtm, height_arctic = ms$arctic - ms$dtm,
            HV_2007 = 10 * log10(ms$HV_2007), HH_2007 = 10 * log10(ms$HH_2007),
            HV_2015 = 10 * log10(ms$HV_2015),
            HH_2015 = 10 * log10(ms$HH_2015))[,
                                              -match(c("HV_2007", "HH_2007", "HV_2015", "HH_2015"),
                                                     names(ms))]
ms_vars <- c("height_glo", "height_arctic", "HV_2007", "HH_2007", "HV_2015", "HH_2015", "VV65",
             "VV131")
ms_names <- c(height_glo = "the GLO-30 surface minus terrain",
              height_arctic = "the ArcticDEM surface minus terrain",
              HV_2007 = "L-band HV of 2007 to 2010", HH_2007 = "L-band HH of 2007 to 2010",
              HV_2015 = "L-band HV of 2015 and 2016", HH_2015 = "L-band HH of 2015 and 2016",
              VV65 = "the ascending C-band mean backscatter",
              VV131 = "the descending C-band mean backscatter")
matsu <- sapply(ms_vars, function(v) {
  x <- ms[[v]]
  ok <- !is.na(x)
  sev_ok <- ok & (ms$pct >= 20 | !ms$dead)
  edge <- ok & (ms$dead | ms$dist >= 500)
  c(n = sum(ok), AUC = auc_ok(x, ms$dead), AUC_severe = auc(x[sev_ok], ms$dead[sev_ok]),
    AUC_edge = auc(x[edge], ms$dead[edge]), dead = mean(x[ok & ms$dead]),
    living = mean(x[ok & !ms$dead]), rho_pct = cor(x[ok], ms$pct[ok], method = "spearman"))
})
dm <- na.omit(ms[, c("dead", "height_glo", "HV_2007", "HH_2007", "VV65", "VV131")])
ms_added <- sapply(list(height = dead ~ height_glo, c_band = dead ~ VV65 + VV131,
                        l_band = dead ~ HV_2007 + HH_2007,
                        c_band_height = dead ~ VV65 + VV131 + height_glo,
                        l_band_height = dead ~ HV_2007 + HH_2007 + height_glo,
                        all = dead ~ VV65 + VV131 + HV_2007 + HH_2007 + height_glo),
                   function(f) auc(predict(glm(f, family = binomial, data = dm)), dm$dead))
ms_year <- with(ms[ms$dead, ],
                sapply(list(height_glo = height_glo, height_arctic = height_arctic,
                            HV_2007 = HV_2007),
                       function(x) tapply(x, year, mean, na.rm = TRUE)))
ms_year_n <- table(ms$year[ms$dead])
ms_trend <- with(ms[ms$dead, ],
                 sapply(list(height_glo = height_glo, height_arctic = height_arctic,
                             HV_2007 = HV_2007),
                        function(x) cor(x, year, method = "spearman", use = "complete.obs")))
```

**Table 3.** Area under the curve (AUC) of each sensor, including PALSAR-2 L-band radar, ranking attacked above unattacked stands on the 2021 severity map (Zwieback et al. 2024b) and 2016–2024 aerial survey.

| Sensor | Severity map | Matanuska-Susitna survey |
|---|---|---|
| Sentinel-1 VV, statewide map | 0.87 |  |
| Sentinel-1 VV, ascending orbit 65 | 0.87 | 0.65 |
| Sentinel-1 VV, descending orbit 131 | 0.84 | 0.63 |
| PALSAR-2 L-band HV | 0.86 | 0.72 |

## Survey validation

```r
pooled_region <- lapply(names(regions),
                        function(nm) region_sample(regions[[nm]],
                                                   sprintf("02.inputs/derived/statewide_%s.csv",
                                                           nm),
                                                   img = pooled, prefix = paste0("pooled_", nm),
                                                   n = 5000))
names(pooled_region) <- names(regions)
region_auc <- sapply(pooled_region, function(s) {
  s$dead <- !is.na(s$year)
  ci <- as.numeric(pROC::ci.auc(pROC::roc(s$dead[!is.na(s$VV)], s$VV[!is.na(s$VV)],
                                          levels = c(FALSE, TRUE), direction = "<",
                                          quiet = TRUE), method = "delong"))
  c(dead = sum(s$dead & !is.na(s$VV)), living = sum(!s$dead & !is.na(s$VV)),
    AUC_VV = auc_ok(s$VV, s$dead), VV_dead = mean(s$VV[s$dead], na.rm = TRUE),
    VV_living = mean(s$VV[!s$dead], na.rm = TRUE),
    above_dead = mean(s$VV[s$dead] >= pooled_strip["thr_VV"], na.rm = TRUE),
    above_living = mean(s$VV[!s$dead] >= pooled_strip["thr_VV"], na.rm = TRUE),
    years = length(unique(s$year[s$dead])), AUC_lo = ci[1], AUC_hi = ci[3])
})
write.csv(region_auc, "03.outputs/statewide_regions.csv")
```

**Table 9.** Statewide map against aerial detection survey, with attacked forest inside a 2016–2024 spruce beetle polygon, unattacked forest surveyed within 10 km but never inside one, area under the curve (AUC) and 95% confidence interval (CI).

|  | Rated susceptible (%) |  |  | Mean VV backscatter (dB) | Cells sampled |  |  |  |
|---|---|---|---|---|---|---|---|---|
| Region | Attacked | Unattacked | AUC | 95% CI | Attacked | Unattacked | Attacked | Unattacked |
| Kenai Peninsula | 79 | 47 | 0.71 | [0.70, 0.72] | -7.9 | -8.4 | 4 998 | 4 900 |
| Matanuska-Susitna | 75 | 40 | 0.72 | [0.71, 0.73] | -7.8 | -8.7 | 5 000 | 4 995 |
| Interior | 30 | 19 | 0.60 | [0.59, 0.62] | -8.7 | -9.0 | 5 000 | 4 147 |

## Susceptible area

```r
state_tif <- "02.inputs/derived/statewide_1km.tif"
if (!file.exists(state_tif)) {
  task <- read.csv(task_csv)
  repeat {
    st <- ee$data$getTaskStatus(task$task)[[1]]$state
    if (st == "COMPLETED") break
    if (st %in% c("FAILED", "CANCELLED")) stop("export ", st)
    Sys.sleep(120)
  }
  a90 <- ee$Image(asset_id)$divide(100)
  raw <- ee$Image(asset_id)
  sus90 <- raw$select("VV")$unmask(0)$gte(unname(round(100 * pooled_strip["thr_VV"])))$
    And(raw$select("scenes")$unmask(0)$gt(0))
  img <- ee$Image$cat(list(a90$select(list("VV", "scenes")), a90$select("forest")$unmask(0),
                           a90$select("forest")$multiply(sus90)$unmask(0)$rename("susceptible")))$
    reduceResolution(ee$Reducer$mean(), maxPixels = 256L)
  b <- sf::st_bbox(sf::st_transform(sf::st_as_sfc(sf::st_bbox(c(xmin = -170, ymin = 54, xmax = -129,
                                                                ymax = 71.5),
                                                              crs = 4326)),
                                    3338))
  x0 <- floor(b$xmin / 1000) * 1000
  y1 <- ceiling(b$ymax / 1000) * 1000
  nc <- ceiling((b$xmax - x0) / 1000)
  nr <- ceiling((y1 - b$ymin) / 1000)
  rows <- split(seq_len(nr), ceiling(seq_len(nr) / 500))
  tile_dir <- "02.inputs/derived/landscape_tiles"
  for (r in rows) {
    f <- file.path(tile_dir, sprintf("state_%04d.tif", min(r)))
    if (file.exists(f)) next
    for (attempt in 1:6) {
      ok <- !inherits(try({
        url <- img$getDownloadURL(list(crs = "EPSG:3338",
                                       crs_transform = c(1000, 0, x0, 0, -1000,
                                                         y1 - (min(r) - 1) * 1000),
                                       dimensions = c(nc, length(r)), format = "GEO_TIFF",
                                       filePerBand = FALSE))
        download.file(url, f, mode = "wb", quiet = TRUE)
      }, silent = TRUE), "try-error")
      if (ok) break
      unlink(f)
      Sys.sleep(30)
    }
    if (!file.exists(f)) stop("tile ", f, " did not download")
  }
  terra::writeRaster(terra::merge(terra::sprc(lapply(list.files(tile_dir, "^state_.*\\.tif$",
                                                                full.names = TRUE),
                                                     terra::rast))),
                     state_tif)
}
alaska_geojson <- "02.inputs/context/alaska_tiger2018.geojson"
if (!file.exists(alaska_geojson))
  download.file(ee$FeatureCollection("TIGER/2018/States")$filter(ee$Filter$eq("NAME", "Alaska"))$
                  getDownloadURL("geojson"), alaska_geojson, quiet = TRUE)
state <- terra::mask(terra::rast(state_tif),
                     terra::vect(sf::st_transform(sf::st_read(alaska_geojson, quiet = TRUE), 3338)))
names(state) <- c("VV", "scenes", "forest", "susceptible")
vv <- state$VV
vv[state$scenes == 0] <- NA
state$VV <- vv
state_area <- do.call(rbind, lapply(c(names(regions), "alaska"), function(nm) {
  v <- if (nm == "alaska") as.data.frame(terra::values(state)) else
    terra::extract(state, terra::vect(reg_sf[reg_sf$region == nm, ]), ID = FALSE)
  v <- v[!is.na(v$forest) & v$forest > 0, ]
  data.frame(region = nm, forest_km2 = sum(v$forest),
             susceptible_km2 = sum(v$susceptible, na.rm = TRUE),
             scenes = median(v$scenes, na.rm = TRUE))
}))
write.csv(state_area, "03.outputs/statewide_area.csv", row.names = FALSE)
```

**Table 8.** Forest (conifer top cover ≥ 5% in 2015, or LANDFIRE spruce where that was missing) and susceptible forest (VV ≥ -8.24 decibels) by region, with median Sentinel-1 scenes per forest cell.

| Region | Forest (km²) | Susceptible (km²) | Susceptible (%) | Scenes |
|---|---|---|---|---|
| Kenai Peninsula | 9 347 | 5 603 | 60 | 49 |
| Matanuska-Susitna | 17 750 | 8 381 | 47 | 57 |
| Interior | 70 639 | 10 105 | 14 | 69 |
| Alaska | 446 963 | 81 945 | 18 | 55 |

<img src="../03.outputs/figures/figure3.png" width="100%" alt="Figure 3">

**Figure 3** Forest rated susceptible per 1 km cell, from none (grey) to all (dark blue), with sparse forest (pale grey), unmapped southeast Alaska (darker grey), survey regions (black), Copper River basin (dashed) and validation strip (frame).

## Release

```r
release_dir <- "03.outputs/release"
release_zip <- file.path(release_dir, "spruce_susceptibility_alaska_90m.zip")
class_asset <- file.path(asset_root, "spruce_susceptibility_alaska_90m_class_v4")
class_csv <- "03.outputs/statewide_class_task.csv"
delayedAssign("a90", ee$Image(asset_id))
thr100 <- round(100 * pooled_strip["thr_VV"])
public <- reticulate::dict(readers = list(), writers = list(), all_users_can_read = TRUE)
share_assets <- TRUE
if (!file.exists(class_csv)) {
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
  write.csv(data.frame(task = task$id, asset = class_asset,
                       started = format(Sys.time(), "%Y-%m-%d %H:%M")),
            class_csv, row.names = FALSE)
}
shared_csv <- "03.outputs/statewide_shared.csv"
if (share_assets && !file.exists(shared_csv)) {
  for (a in c(asset_id, class_asset)) ee$data$setAssetAcl(a, public)
  write.csv(data.frame(asset = c(asset_id, class_asset),
                       shared = format(Sys.time(), "%Y-%m-%d %H:%M")),
            shared_csv, row.names = FALSE)
}
if (!file.exists(release_zip) && !is.null(ee_module)) {
  tile_dir <- "02.inputs/derived/release_tiles"
  dir.create(tile_dir, showWarnings = FALSE)
  dir.create(release_dir, showWarnings = FALSE)
  g <- ee$data$getAsset(asset_id)$bands[[1]]$grid
  x0 <- g$affineTransform$translateX
  y1 <- g$affineTransform$translateY
  nc <- g$dimensions$width
  nr <- g$dimensions$height
  fetch <- function(img, prefix, step) {
    for (r in split(seq_len(nr),
                    ceiling(seq_len(nr) / step))) for (cc in split(seq_len(nc),
                                                                   ceiling(seq_len(nc) / step))) {
      f <- file.path(tile_dir, sprintf("%s_%05d_%05d.tif", prefix, min(r), min(cc)))
      if (file.exists(f)) next
      for (attempt in 1:6) {
        ok <- !inherits(try({
          url <- img$getDownloadURL(list(crs = "EPSG:3338",
                                         crs_transform = c(90, 0, x0 + (min(cc) - 1) * 90, 0, -90,
                                                           y1 - (min(r) - 1) * 90),
                                         dimensions = c(length(cc), length(r)), format = "GEO_TIFF",
                                         filePerBand = FALSE))
          download.file(url, f, mode = "wb", quiet = TRUE)
        }, silent = TRUE), "try-error")
        if (ok) break
        unlink(f)
        Sys.sleep(30)
      }
      if (!file.exists(f)) stop("tile ", f, " did not download")
    }
    list.files(tile_dir, paste0("^", prefix, "_.*\\.tif$"), full.names = TRUE)
  }
  full_tiles <- fetch(a90$clip(ak)$unmask(-32768L), "full", 2000L)
  repeat {
    st <- ee$data$getTaskStatus(read.csv(class_csv)$task)[[1]]$state
    if (st == "COMPLETED") break
    if (st %in% c("FAILED", "CANCELLED")) stop("class export ", st)
    Sys.sleep(120)
  }
  class_tiles <- fetch(ee$Image(class_asset)$unmask(0L, FALSE), "class", 4800L)
  full_tif <- file.path(release_dir, "spruce_susceptibility_alaska_90m.tif")
  class_tif <- file.path(release_dir, "spruce_susceptibility_alaska_90m_class.tif")
  vrt <- file.path(tile_dir, "full.vrt")
  sf::gdal_utils("buildvrt", full_tiles, vrt, quiet = TRUE)
  x <- readLines(vrt)
  for (i in 1:3) x <- sub(
    sprintf('(<VRTRasterBand dataType="Int16" band="%d"[^>]*>)', i),
    sprintf("\\1<Description>%s</Description><Scale>0.01</Scale><Offset>0</Offset>",
            c("VV", "scenes", "forest")[i]),
    x)
  writeLines(x, vrt)
  sf::gdal_utils("translate", vrt, full_tif,
                 options = c("-of", "COG", "-co", "COMPRESS=DEFLATE", "-co", "PREDICTOR=2", "-co",
                             "RESAMPLING=AVERAGE", "-co", "BIGTIFF=IF_SAFER", "-co",
                             "NUM_THREADS=ALL_CPUS"),
                 quiet = TRUE)
  cvrt <- file.path(tile_dir, "class.vrt")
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
  fill <- function(txt, vals) {
    for (k in names(vals)) txt <- gsub(paste0("{{", k, "}}"), vals[[k]], txt, fixed = TRUE)
    txt
  }
  share <- function(nm) sprintf("%.0f", 100 * state_area$susceptible_km2[state_area$region == nm] /
                                  state_area$forest_km2[state_area$region == nm])
  vals <- list(
    date = format(Sys.Date(), "%d %B %Y"), thr = sprintf("%.2f", pooled_strip["thr_VV"]),
    thr100 = sprintf("%d", thr100), n_dead = format(pooled_strip["n_dead"], big.mark = " "),
    n_alive = format(pooled_strip["n_alive"], big.mark = " "),
    sens = sprintf("%.0f", 100 * pooled_strip["sens_VV"]),
    spec = sprintf("%.0f", 100 * pooled_strip["spec_VV"]),
    oa = sprintf("%.0f", 100 * pooled_strip["acc_VV"]), auc = sprintf("%.2f", pooled_strip["AUC"]),
    kappa = sprintf("%.2f", dsev$kappa[dsev$source == "Sentinel-1 VV, statewide product"]),
    auc_kenai = sprintf("%.2f", region_auc["AUC_VV", "kenai"]),
    auc_matsu = sprintf("%.2f", region_auc["AUC_VV", "matsu"]),
    auc_copper = sprintf("%.2f", region_auc["AUC_VV", "copper"]),
    auc_interior = sprintf("%.2f", region_auc["AUC_VV", "interior"]),
    forest_km2 = format(round(state_area$forest_km2[state_area$region == "alaska"]),
                        big.mark = " "),
    susc_pct = share("alaska"), kenai_pct = share("kenai"), matsu_pct = share("matsu"),
    copper_pct = share("copper"), interior_pct = share("interior"),
    scenes = sprintf("%d", pooled_strip["scenes"]), angle_slope = sprintf("%.3f", angle_slope),
    ncol = format(nc, big.mark = " "), nrow = format(nr, big.mark = " "),
    x0 = format(x0, big.mark = " "), y1 = format(y1, big.mark = " "),
    size_full = sprintf("%.0f", file.size(full_tif) / 1e6),
    size_class = sprintf("%.0f", file.size(class_tif) / 1e6),
    asset = asset_id, class_asset = class_asset,
    release_url = paste0("https://github.com/seamusrobertmurphy/",
                         "alaska-spruce-beetle-susceptibility-map/releases/tag/map-v1.0")
  )
  writeLines(fill(readLines(file.path(release_dir, "README_template.md")), vals),
             file.path(release_dir, "README.md"))
  files <- c(full_tif, class_tif, paste0(class_tif, ".aux.xml"),
             file.path(release_dir,
                       c("spruce_susceptibility_alaska_90m_class.qml", "README.md")))
  files <- files[file.exists(files)]
  utils::zip(release_zip, files, flags = "-j -0")
}
```

Public asset, `projects/srmurphy/assets/sbsa/sbsa_class_v1`, drawn in the [viewer](https://srmurphy.projects.earthengine.app/view/spruce-beetle-susceptibility-map).

Published files, [`sbsa_90m_v1.tif`](../03.outputs/sbsa-v1/sbsa_90m_v1.tif) and [`sbsa_class_v1.tif`](../03.outputs/sbsa-v1/sbsa_class_v1.tif), also in Zenodo at https://doi.org/10.5281/zenodo.24750105.
