/// No Windows build to read (the web).
bool get hostReportsWindows => false;

int get hostWindowsBuild => 0;

/// No `flutter test` run to tell apart (the web).
bool get hostIsTest => false;

/// No headless environment to read (the web).
bool get hostIsHeadless => false;
