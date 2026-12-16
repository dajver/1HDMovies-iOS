import SwiftUI

struct SearchView: View {
    @State private var viewModel = SearchViewModel()
    @FocusState private var isSearchFocused: Bool
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var columns: [GridItem] {
        let count = horizontalSizeClass == .regular ? 6 : 3
        return Array(repeating: GridItem(.flexible(), spacing: 12), count: count)
    }

    private var cardHeight: CGFloat { horizontalSizeClass == .regular ? 220 : 160 }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.gray)
                TextField("Search movies, TV shows...", text: $viewModel.searchText)
                    .focused($isSearchFocused)
                    .foregroundColor(.white)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .onSubmit { viewModel.saveCurrentQuery() }
                if !viewModel.searchText.isEmpty {
                    Button {
                        viewModel.searchText = ""
                        viewModel.searchResults = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.gray)
                    }
                }
            }
            .padding(12)
            .background(Color.gray.opacity(0.2))
            .cornerRadius(10)
            .padding()
            .frame(maxWidth: horizontalSizeClass == .regular ? 600 : .infinity)

            if viewModel.searchText.isEmpty {
                recentSearches
            } else if viewModel.isLoading {
                Spacer()
                ProgressView()
                Spacer()
            } else if viewModel.searchResults.isEmpty && !viewModel.searchText.isEmpty {
                Spacer()
                Text("No results found")
                    .foregroundColor(.gray)
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(viewModel.searchResults) { movie in
                            FocusableMovieCard(movie: movie, width: .infinity, height: cardHeight)
                                .frame(maxWidth: .infinity)
                                // Opening a result means the query was worth keeping.
                                .simultaneousGesture(TapGesture().onEnded { viewModel.saveCurrentQuery() })
                        }
                    }
                    .padding()
                }
            }
        }
        .background(Color.black)
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // With saved searches to pick from, don't cover them with the keyboard.
            isSearchFocused = viewModel.history.queries.isEmpty
        }
    }

    // MARK: - Recent searches

    @ViewBuilder
    private var recentSearches: some View {
        let queries = viewModel.history.queries
        if queries.isEmpty {
            Spacer()
        } else {
            List {
                Section {
                    ForEach(queries, id: \.self) { query in
                        Button {
                            isSearchFocused = false
                            viewModel.runSaved(query)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .foregroundColor(.gray)
                                Text(query)
                                    .foregroundColor(.white)
                                Spacer()
                                Button {
                                    viewModel.history.remove(query)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.caption)
                                        .foregroundColor(.gray)
                                        .padding(6)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.gray.opacity(0.15))
                    }
                    .onDelete { offsets in
                        offsets.map { queries[$0] }.forEach(viewModel.history.remove)
                    }
                } header: {
                    HStack {
                        Text("Recent Searches")
                        Spacer()
                        Button("Clear") { viewModel.history.clear() }
                            .font(.caption)
                            .textCase(nil)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: horizontalSizeClass == .regular ? 600 : .infinity)
        }
    }
}
