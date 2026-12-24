CREATE VIRTUAL TABLE places USING rtree(
    id, min_latitude, max_latitude, min_longitude, max_longitude,
    +latitude REAL, +longitude REAL, +name TEXT, +country TEXT
);

INSERT INTO places
SELECT NULL, latitude, latitude, longitude, longitude, latitude, longitude, name, 'JP'
FROM (
    SELECT CAST("緯度" AS REAL) AS latitude, CAST("経度" AS REAL) AS longitude,
        "都道府県名" || ' ' || "市区町村名" || ' ' || "大字町丁目名" AS name
    FROM addresses
    WHERE "緯度" <> '' AND "経度" <> ''
);

INSERT INTO places
SELECT NULL, latitude, latitude, longitude, longitude, latitude, longitude, name, country
FROM (
    SELECT CAST(city.value ->> 'lat' AS REAL) AS latitude, CAST(city.value ->> 'lng' AS REAL) AS longitude,
        coalesce(regions.name || ' ', '') || (city.value ->> 'name') AS name, city.value ->> 'country' AS country
    FROM json_each(CAST(readfile('cities.json') AS TEXT)) AS city
    LEFT JOIN regions ON regions.code = (city.value ->> 'country') || '.' || (city.value ->> 'admin1')
    WHERE city.value ->> 'country' <> 'JP'
);

DROP TABLE addresses;
DROP TABLE regions;
VACUUM;
