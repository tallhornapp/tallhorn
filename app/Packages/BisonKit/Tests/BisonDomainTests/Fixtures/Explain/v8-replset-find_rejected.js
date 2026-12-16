{
  explainVersion: "1",
  queryPlanner: {
    namespace: "test_249B498365534BDFBEC6.orders",
    parsedQuery: {
      $and: [
        {
          status: {
            $eq: "paid"
          }
        },
        {
          n: {
            $gt: 100
          }
        }
      ]
    },
    indexFilterSet: false,
    queryHash: "B6A4A081",
    planCacheShapeHash: "B6A4A081",
    planCacheKey: "311673CA",
    optimizationTimeMillis: 0,
    maxIndexedOrSolutionsReached: false,
    maxIndexedAndSolutionsReached: false,
    maxScansToExplodeReached: false,
    prunedSimilarIndexes: false,
    winningPlan: {
      isCached: false,
      stage: "FETCH",
      filter: {
        n: {
          $gt: 100
        }
      },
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
            "[\"paid\", \"paid\"]"
          ],
          createdAt: [
            "[MaxKey, MinKey]"
          ]
        }
      }
    },
    rejectedPlans: [
      {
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
            n: [
              "(100, inf.0]"
            ],
            status: [
              "[\"paid\", \"paid\"]"
            ]
          }
        }
      }
    ]
  },
  executionStats: {
    executionSuccess: true,
    nReturned: 300,
    executionTimeMillis: 0,
    totalKeysExamined: 334,
    totalDocsExamined: 334,
    executionStages: {
      isCached: false,
      stage: "FETCH",
      filter: {
        n: {
          $gt: 100
        }
      },
      nReturned: 300,
      executionTimeMillisEstimate: 0,
      works: 335,
      advanced: 300,
      needTime: 34,
      needYield: 0,
      saveState: 0,
      restoreState: 0,
      isEOF: 1,
      docsExamined: 334,
      alreadyHasObj: 0,
      inputStage: {
        stage: "IXSCAN",
        nReturned: 334,
        executionTimeMillisEstimate: 0,
        works: 335,
        advanced: 334,
        needTime: 0,
        needYield: 0,
        saveState: 0,
        restoreState: 0,
        isEOF: 1,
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
            "[\"paid\", \"paid\"]"
          ],
          createdAt: [
            "[MaxKey, MinKey]"
          ]
        },
        keysExamined: 334,
        seeks: 1,
        dupsTested: 0,
        dupsDropped: 0
      }
    }
  },
  queryShapeHash: "D26637FB1590D9AFEE60676F71F307BC89B0598361C184E14429515181D99B80",
  command: {
    find: "orders",
    filter: {
      n: {
        $gt: 100
      },
      status: "paid"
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