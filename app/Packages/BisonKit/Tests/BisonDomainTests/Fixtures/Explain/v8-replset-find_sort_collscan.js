{
  explainVersion: "1",
  queryPlanner: {
    namespace: "test_249B498365534BDFBEC6.orders",
    parsedQuery: {},
    indexFilterSet: false,
    queryHash: "22F77883",
    planCacheShapeHash: "22F77883",
    planCacheKey: "922E4C9F",
    optimizationTimeMillis: 0,
    maxIndexedOrSolutionsReached: false,
    maxIndexedAndSolutionsReached: false,
    maxScansToExplodeReached: false,
    prunedSimilarIndexes: false,
    winningPlan: {
      isCached: false,
      stage: "SORT",
      sortPattern: {
        createdAt: 1,
        x: 1
      },
      memLimit: 104857600,
      limitAmount: 5,
      type: "simple",
      inputStage: {
        stage: "COLLSCAN",
        direction: "forward"
      }
    },
    rejectedPlans: []
  },
  executionStats: {
    executionSuccess: true,
    nReturned: 5,
    executionTimeMillis: 0,
    totalKeysExamined: 0,
    totalDocsExamined: 1000,
    executionStages: {
      isCached: false,
      stage: "SORT",
      nReturned: 5,
      executionTimeMillisEstimate: 0,
      works: 1007,
      advanced: 5,
      needTime: 1001,
      needYield: 0,
      saveState: 0,
      restoreState: 0,
      isEOF: 1,
      sortPattern: {
        createdAt: 1,
        x: 1
      },
      memLimit: 104857600,
      limitAmount: 5,
      type: "simple",
      totalDataSizeSorted: 987,
      usedDisk: false,
      spills: 0,
      spilledDataStorageSize: 0,
      inputStage: {
        stage: "COLLSCAN",
        nReturned: 1000,
        executionTimeMillisEstimate: 0,
        works: 1001,
        advanced: 1000,
        needTime: 0,
        needYield: 0,
        saveState: 0,
        restoreState: 0,
        isEOF: 1,
        direction: "forward",
        docsExamined: 1000
      }
    }
  },
  queryShapeHash: "EA5D468EC620413C7A41ABADD28D07A4855C7A3EE64427EE9D7FB849C8E508B8",
  command: {
    find: "orders",
    filter: {},
    sort: {
      createdAt: 1,
      x: 1
    },
    limit: NumberLong("5"),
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