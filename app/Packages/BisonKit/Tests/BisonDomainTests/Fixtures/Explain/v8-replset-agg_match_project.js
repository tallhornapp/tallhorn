{
  explainVersion: "1",
  queryPlanner: {
    namespace: "test_249B498365534BDFBEC6.orders",
    parsedQuery: {
      n: {
        $lt: 50
      }
    },
    indexFilterSet: false,
    queryHash: "B2344056",
    planCacheShapeHash: "B2344056",
    planCacheKey: "5CB10CFA",
    optimizationTimeMillis: 0,
    optimizedPipeline: true,
    maxIndexedOrSolutionsReached: false,
    maxIndexedAndSolutionsReached: false,
    maxScansToExplodeReached: false,
    prunedSimilarIndexes: false,
    winningPlan: {
      isCached: false,
      stage: "PROJECTION_SIMPLE",
      transformBy: {
        _id: true,
        n: true
      },
      inputStage: {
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
            n: [
              "[-inf.0, 50)"
            ],
            status: [
              "[MinKey, MaxKey]"
            ]
          }
        }
      }
    },
    rejectedPlans: []
  },
  executionStats: {
    executionSuccess: true,
    nReturned: 50,
    executionTimeMillis: 0,
    totalKeysExamined: 50,
    totalDocsExamined: 50,
    executionStages: {
      isCached: false,
      stage: "PROJECTION_SIMPLE",
      nReturned: 50,
      executionTimeMillisEstimate: 0,
      works: 51,
      advanced: 50,
      needTime: 0,
      needYield: 0,
      saveState: 0,
      restoreState: 0,
      isEOF: 1,
      transformBy: {
        _id: true,
        n: true
      },
      inputStage: {
        stage: "FETCH",
        nReturned: 50,
        executionTimeMillisEstimate: 0,
        works: 51,
        advanced: 50,
        needTime: 0,
        needYield: 0,
        saveState: 0,
        restoreState: 0,
        isEOF: 1,
        docsExamined: 50,
        alreadyHasObj: 0,
        inputStage: {
          stage: "IXSCAN",
          nReturned: 50,
          executionTimeMillisEstimate: 0,
          works: 51,
          advanced: 50,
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
            n: [
              "[-inf.0, 50)"
            ],
            status: [
              "[MinKey, MaxKey]"
            ]
          },
          keysExamined: 50,
          seeks: 1,
          dupsTested: 0,
          dupsDropped: 0
        }
      }
    }
  },
  queryShapeHash: "271C174B1A93AD49B1362367E1C2814E1C319C66120C77AED4A1C423F2DBD8F8",
  command: {
    aggregate: "orders",
    pipeline: [
      {
        $match: {
          n: {
            $lt: 50
          }
        }
      },
      {
        $project: {
          n: 1
        }
      }
    ],
    cursor: {},
    allowDiskUse: false,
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