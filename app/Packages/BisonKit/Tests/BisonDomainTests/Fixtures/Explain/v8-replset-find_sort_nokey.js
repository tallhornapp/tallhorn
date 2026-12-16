{
  explainVersion: "1",
  queryPlanner: {
    namespace: "test_249B498365534BDFBEC6.orders",
    parsedQuery: {
      status: {
        $eq: "new"
      }
    },
    indexFilterSet: false,
    queryHash: "C91A946F",
    planCacheShapeHash: "C91A946F",
    planCacheKey: "BD30D57A",
    optimizationTimeMillis: 0,
    maxIndexedOrSolutionsReached: false,
    maxIndexedAndSolutionsReached: false,
    maxScansToExplodeReached: false,
    prunedSimilarIndexes: false,
    winningPlan: {
      isCached: false,
      stage: "LIMIT",
      limitAmount: 5,
      inputStage: {
        stage: "FETCH",
        filter: {
          status: {
            $eq: "new"
          }
        },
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
          direction: "backward",
          indexBounds: {
            n: [
              "[MaxKey, MinKey]"
            ],
            status: [
              "[MaxKey, MinKey]"
            ]
          }
        }
      }
    },
    rejectedPlans: [
      {
        isCached: false,
        stage: "SORT",
        sortPattern: {
          n: -1
        },
        memLimit: 104857600,
        limitAmount: 5,
        type: "simple",
        inputStage: {
          stage: "FETCH",
          inputStage: {
            stage: "IXSCAN",
            keyPattern: {
              status: 1,
              createdAt: -1
            },
            indexName: "status_1_createdAt_-1",
            isMultiKey: false,
            multiKeyPaths: {
              status: [],
              createdAt: []
            },
            isUnique: false,
            isSparse: false,
            isPartial: false,
            indexVersion: 2,
            direction: "forward",
            indexBounds: {
              status: [
                "[\"new\", \"new\"]"
              ],
              createdAt: [
                "[MaxKey, MinKey]"
              ]
            }
          }
        }
      }
    ]
  },
  executionStats: {
    executionSuccess: true,
    nReturned: 5,
    executionTimeMillis: 0,
    totalKeysExamined: 8,
    totalDocsExamined: 8,
    executionStages: {
      isCached: false,
      stage: "LIMIT",
      nReturned: 5,
      executionTimeMillisEstimate: 0,
      works: 9,
      advanced: 5,
      needTime: 3,
      needYield: 0,
      saveState: 0,
      restoreState: 0,
      isEOF: 1,
      limitAmount: 5,
      inputStage: {
        stage: "FETCH",
        filter: {
          status: {
            $eq: "new"
          }
        },
        nReturned: 5,
        executionTimeMillisEstimate: 0,
        works: 8,
        advanced: 5,
        needTime: 3,
        needYield: 0,
        saveState: 0,
        restoreState: 0,
        isEOF: 0,
        docsExamined: 8,
        alreadyHasObj: 0,
        inputStage: {
          stage: "IXSCAN",
          nReturned: 8,
          executionTimeMillisEstimate: 0,
          works: 8,
          advanced: 8,
          needTime: 0,
          needYield: 0,
          saveState: 0,
          restoreState: 0,
          isEOF: 0,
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
          direction: "backward",
          indexBounds: {
            n: [
              "[MaxKey, MinKey]"
            ],
            status: [
              "[MaxKey, MinKey]"
            ]
          },
          keysExamined: 8,
          seeks: 1,
          dupsTested: 0,
          dupsDropped: 0
        }
      }
    }
  },
  queryShapeHash: "EDB470BFBD287ABBF701C27EB4CDBCFBF45A5347BA8C036DAA4E15327EA761C2",
  command: {
    find: "orders",
    filter: {
      status: "new"
    },
    sort: {
      n: -1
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