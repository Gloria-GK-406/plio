// UniFFI does not emit Swift default arguments for enum-valued record fields.
public extension QueryFilter {
    init(query: String? = nil, kinds: [ItemKind] = [], sourceAppIds: [String] = [],
         cursor: CardCursor? = nil, limit: UInt32 = 50) {
        self.init(scope: .history, query: query, kinds: kinds, sourceAppIds: sourceAppIds,
                  cursor: cursor, limit: limit)
    }
}
