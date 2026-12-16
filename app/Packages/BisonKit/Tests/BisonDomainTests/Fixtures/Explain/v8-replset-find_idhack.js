{
  explainVersion: "1",
  queryPlanner: {
    namespace: "test_249B498365534BDFBEC6.orders",
    parsedQuery: {
      _id: {
        $eq: 5
      }
    },
    indexFilterSet: false,
    queryHash: "9B5DE45B",
    planCacheShapeHash: "9B5DE45B",
    planCacheKey: "B4738D99",
    optimizationTimeMillis: 0,
    maxIndexedOrSolutionsReached: false,
    maxIndexedAndSolutionsReached: false,
    maxScansToExplodeReached: false,
    prunedSimilarIndexes: false,
    winningPlan: {
      isCached: false,
      stage: "EXPRESS_IXSCAN",
      keyPattern: "{ _id: 1 }",
      indexName: "_id_"
    },
    rejectedPlans: []
  },
  executionStats: {
    executionSuccess: true,
    nReturned: 0,
    executionTimeMillis: 0,
    totalKeysExamined: 0,
    totalDocsExamined: 0,
    executionStages: {
      isCached: false,
      stage: "EXPRESS_IXSCAN",
      keyPattern: "{ _id: 1 }",
      indexName: "_id_",
      keysExamined: 0,
      docsExamined: 0,
      nReturned: 0
    }
  },
  command: {
    find: "orders",
    filter: {
      _id: 5
    },
    limit: NumberLong("1"),
    $db: "test_249B498365534BDFBEC6"
  },
  serverInfo: {
    host: "localhost",
    port: 0,
    version: "8.0.32",
    gitVersion: "f9eb55a7cc900f33a722a5b32a0fdbf54385c749"
  },
  serverParameters: {
    internalQueryFacetBufferSizeBytes: 104857600,
    internalQueryFacetMaxOutputDocSizeBytes: 104857600,
    internalLookupStageIntermediateDocumentMaxSizeBytes: 104857600,
    internalDocumentSourceGroupMaxMemoryBytes: 104857600,
    internalQueryMaxBlockingSortMemoryUsageBytes: 104857600,
    internalQueryProhibitBlockingMergeOnMongoS: 0,
    internalQueryMaxAddToSetBytes: 104857600,
    internalDocumentSourceSetWindowFieldsMaxMemoryBytes: 104857600,
    internalQueryFrameworkControl: "trySbeRestricted",
    internalQueryPlannerIgnoreIndexWithCollationForRegex: 1
  },
  ok: Double(1),
  $clusterTime: {
    clusterTime: Timestamp({ t: 1790618067, i: 24 }),
    signature: {
      hash: BinData(0, "AAAAAAAAAAAAAAAAAAAAAAAAAAA="),
      keyId: NumberLong("0")
    }
  },
  operationTime: Timestamp({ t: 1790618067, i: 24 })
}