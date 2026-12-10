import SwiftUI

struct SplashView: View {
    @State private var isActive = false
    @State private var viewModel = DashboardViewModel()

    var body: some View {
        if isActive {
            MainTabView(viewModel: viewModel)
        } else {
            ZStack {
                Color.black.ignoresSafeArea()
                Image("SplashLogo")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 220)
            }
            .task {
                // Settle the domain first so the dashboard isn't built from a
                // fallback mirror's (older) catalogue. No-op on the main domain.
                await SiteDomain.returnToPreferredIfNeeded()
                await viewModel.fetchAll()
                withAnimation { isActive = true }
            }
        }
    }
}

struct MainTabView: View {
    var viewModel: DashboardViewModel

    var body: some View {
        DashboardView(viewModel: viewModel)
            .preferredColorScheme(.dark)
    }
}
