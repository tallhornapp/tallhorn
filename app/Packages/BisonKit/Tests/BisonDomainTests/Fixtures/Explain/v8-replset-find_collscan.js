{
  explainVersion: "1",
  queryPlanner: {
    namespace: "test_249B498365534BDFBEC6.orders",
    parsedQuery: {
      createdAt: {
        $gt: ISODate("1970-01-01T00:16:30.000Z")
      }
    },
    indexFilterSet: false,
    queryHash: "3547EB0A",
    planCacheShapeHash: "3547EB0A",
    planCacheKey: "0CA2BE0B",
    optimizationTimeMillis: 0,
    maxIndexedOrSolutionsReached: false,
    maxIndexedAndSolutionsReached: false,
    maxScansToExplodeReached: false,
    prunedSimilarIndexes: false,
    winningPlan: {
      isCached: false,
      stage: "COLLSCAN",
      filter: {
        createdAt: {
          $gt: ISODate("1970-01-01T00:16:30.000Z")
        }
      },
      direction: "forward"
    },
    rejectedPlans: []
  },
  executionStats: {
    executionSuccess: true,
    nReturned: 9,
    executionTimeMillis: 0,
    totalKeysExamined: 0,
    totalDocsExamined: 1000,
    executionStages: {
      isCached: false,
      stage: "COLLSCAN",
      filter: {
        createdAt: {
          $gt: ISODate("1970-01-01T00:16:30.000Z")
        }
      },
      nReturned: 9,
      executionTimeMillisEstimate: 0,
      works: 1001,
      advanced: 9,
      needTime: 991,
      needYield: 0,
      saveState: 0,
      restoreState: 0,
      isEOF: 1,
      direction: "forward",
      docsExamined: 1000
    }
  },
  queryShapeHash: "0B486E267AE11CA4FC5A5F069DAF98CF27E99EB3676C87E8263C91618CB6C70A",
  command: {
    find: "orders",
    filter: {
      createdAt: {
        $gt: ISODate("1970-01-01T00:16:30.000Z")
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