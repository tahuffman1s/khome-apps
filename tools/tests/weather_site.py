#!/usr/bin/env python3
"""A stand-in for Open-Meteo, for the Weather app's emulator test: writes a week's
forecast that starts today, and a search's answer, as the files a plain web server
hands out.

    python3 weather_site.py <folder>
"""
import datetime
import json
import math
import os
import sys

out = sys.argv[1]
os.makedirs(os.path.join(out, "v1"), exist_ok=True)

now = datetime.datetime.now().replace(minute=0, second=0, microsecond=0)
start = now.replace(hour=0)
offset = round((datetime.datetime.now() - datetime.datetime.utcnow()).total_seconds() / 900) * 900

# One code for each day, so the week shows most of the pictures.
codes = [2, 61, 3, 0, 95, 73, 45]
highs = [11.4, 9.0, 7.6, 12.8, 14.1, 1.2, 4.9]
lows = [4.2, 5.1, 1.0, 2.3, 8.0, -3.6, -0.4]
rain = [20, 85, 35, 0, 70, 90, 10]

hourly = {k: [] for k in ("time", "temperature_2m", "apparent_temperature", "relative_humidity_2m",
                          "weather_code", "wind_speed_10m", "precipitation_probability", "is_day")}
for h in range(7 * 24):
    t = start + datetime.timedelta(hours=h)
    d = h // 24
    swing = math.sin((t.hour - 9) / 24 * 2 * math.pi)
    temp = round((highs[d] + lows[d]) / 2 + swing * (highs[d] - lows[d]) / 2, 1)
    hourly["time"].append(t.strftime("%Y-%m-%dT%H:%M"))
    hourly["temperature_2m"].append(temp)
    hourly["apparent_temperature"].append(round(temp - 1.8, 1))
    hourly["relative_humidity_2m"].append(60 + (h * 7) % 30)
    hourly["weather_code"].append(codes[d] if t.hour % 6 else 2)
    hourly["wind_speed_10m"].append(8 + (h * 5) % 20)
    # The service has no chance of rain for the last hours of its week.
    hourly["precipitation_probability"].append(None if h > 150 else (rain[d] if t.hour % 4 else 5))
    hourly["is_day"].append(1 if 7 <= t.hour < 17 else 0)

i = now.hour
forecast = {
    "latitude": 45.52, "longitude": -122.68, "utc_offset_seconds": offset, "timezone": "Test/Here",
    "current": {
        "time": datetime.datetime.now().strftime("%Y-%m-%dT%H:%M"),
        "temperature_2m": hourly["temperature_2m"][i], "apparent_temperature": hourly["apparent_temperature"][i],
        "relative_humidity_2m": 71, "weather_code": 2, "wind_speed_10m": 14.4, "is_day": hourly["is_day"][i],
    },
    "hourly": hourly,
    "daily": {
        "time": [(start + datetime.timedelta(days=d)).strftime("%Y-%m-%d") for d in range(7)],
        "weather_code": codes, "temperature_2m_max": highs, "temperature_2m_min": lows,
        "precipitation_probability_max": rain,
        "sunrise": [(start + datetime.timedelta(days=d, hours=7, minutes=31 + d)).strftime("%Y-%m-%dT%H:%M") for d in range(7)],
        "sunset": [(start + datetime.timedelta(days=d, hours=16, minutes=27)).strftime("%Y-%m-%dT%H:%M") for d in range(7)],
    },
}
search = {"results": [
    {"name": "Portland", "latitude": 45.52345, "longitude": -122.67621, "country_code": "US",
     "country": "United States", "admin1": "Oregon"},
    {"name": "Portland", "latitude": 43.65737, "longitude": -70.2589, "country_code": "US",
     "country": "United States", "admin1": "Maine"},
    {"name": "Portland", "latitude": -38.34306, "longitude": 141.60416, "country_code": "AU",
     "country": "Australia", "admin1": "Victoria"},
]}
with open(os.path.join(out, "v1", "forecast"), "w") as f:
    json.dump(forecast, f)
with open(os.path.join(out, "v1", "search"), "w") as f:
    json.dump(search, f)
