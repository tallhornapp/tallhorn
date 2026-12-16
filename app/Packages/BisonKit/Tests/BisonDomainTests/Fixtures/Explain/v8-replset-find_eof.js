{
  explainVersion: "1",
  queryPlanner: {
    namespace: "test_249B498365534BDFBEC6.orders",
    parsedQuery: {
      $and: [
        {
          n: {
            $lt: 2
          }
        },
        {
          n: {
            $gt: 5
          }
        }
      ]
    },
    indexFilterSet: false,
    queryHash: "DD409EDF",
    planCacheShapeHash: "DD409EDF",
    planCacheKey: "90D072A8",
    optimizationTimeMillis: 0,
    maxIndexedOrSolutionsReached: false,
    maxIndexedAndSolutionsReached: false,
    maxScansToExplodeReached: false,
    prunedSimilarIndexes: false,
    winningPlan: {
      isCached: false,
      stage: "FETCH",
      inputStage: {
        stage: "IXSCAN",
        keyPattern: {
          n: 1,
          status: 1
        },
        indexName: "n_1_status_1",
        isMultiKey: false,
        multiKeyPaths: {
          n: [],
          status: []
        },
        isUnique: false,
        isSparse: false,
        isPartial: false,
        indexVersion: 2,
        direction: "forward",
        indexBounds: {
          n: [],
          status: [
            "[MinKey, MaxKey]"
          ]
        }
      }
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
      stage: "FETCH",
      nReturned: 0,
      executionTimeMillisEstimate: 0,
      works: 1,
      advanced: 0,
      needTime: 0,
      needYield: 0,
      saveState: 0,
      restoreState: 0,
      isEOF: 1,
      docsExamined: 0,
      alreadyHasObj: 0,
      inputStage: {
        stage: "IXSCAN",
        nReturned: 0,
        executionTimeMillisEstimate: 0,
        works: 1,
        advanced: 0,
        needTime: 0,
        needYield: 0,
        saveState: 0,
        restoreState: 0,
        isEOF: 1,
        keyPattern: {
          n: 1,
          status: 1
        },
        indexName: "n_1_status_1",
        isMultiKey: false,
        multiKeyPaths: {
          n: [],
          status: []
        },
        isUnique: false,
        isSparse: false,
        isPartial: false,
        indexVersion: 2,
        direction: "forward",
        indexBounds: {
          n: [],
          status: [
            "[MinKey, MaxKey]"
          ]
        },
        keysExamined: 0,
        seeks: 1,
        dupsTested: 0,
        dupsDropped: 0
      }
    }
  },
  queryShapeHash: "B349752E3B90CBE6DD172A4BFA11F8309CD4729FE3427F0BE88F777591EEA718",
  command: {
    find: "orders",
    filter: {
      n: {
        $gt: 5,
        $lt: 2
      }
    },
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