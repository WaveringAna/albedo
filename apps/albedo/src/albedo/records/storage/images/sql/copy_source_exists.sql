SELECT EXISTS(SELECT 1 FROM images WHERE hash=@source) AS present;
