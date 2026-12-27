# cv2 iOS compatibility layer

Pure Python `cv2` subset used by March7thAssistant on iOS, implemented on
NumPy + SciPy.ndimage + Pillow (all already bundled).  Drop `cv2/` into
`site-packages/`; no compilation or extension is required.

Implemented: cvtColor (RGB/BGR/GRAY/HSV/YUV, alpha), resize (nearest/linear
exact, area, cubic fallback), copyMakeBorder, rotate, inRange, threshold,
morphologyEx/getStructuringElement, matchTemplate (all TM_* incl. mask),
minMaxLoc, connectedComponentsWithStats, findContours/boundingRect/
contourArea/arcLength/approxPolyDP/convexHull/moments, absdiff/min/max/split/
merge/reduce/addWeighted, blur/GaussianBlur/medianBlur/Laplacian/Sobel,
warpAffine/warpPerspective/perspectiveTransform, imdecode/imread/imencode,
rectangle/drawContours, HoughCircles (simple gradient vote), QRCodeDetector
(no-op stub until a QR decoder is available).
