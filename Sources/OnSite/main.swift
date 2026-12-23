#if os(macOS)
OnSiteApp.main()
#else
// The GUI app is macOS-only. On other platforms use `messenger-server`.
print("OnSite is a macOS app. Use messenger-server on this platform.")
#endif
