{
  queryPlanner: {
    winningPlan: {
      stage: "SINGLE_SHARD",
      shards: [
        {
          explainVersion: "1",
          shardName: "replSet-89a889c8-deed-4875-9845-fb53101f4d6b",
          connectionString: "replSet-89a889c8-deed-4875-9845-fb53101f4d6b/127.0.0.1:56449,127.0.0.1:56451,127.0.0.1:56457",
          serverInfo: {
            host: "localhost",
            port: 0,
            version: "8.0.32",
            gitVersion: "f9eb55a7cc900f33a722a5b32a0fdbf54385c749"
          },
          namespace: "test_B260D0A1873749458F00.orders",
          parsedQuery: {
            status: {
              $eq: "paid"
            }
          },
          indexFilterSet: false,
          queryHash: "7545EEA0",
          planCacheShapeHash: "7545EEA0",
          planCacheKey: "54356BB9",
          optimizationTimeMillis: 0,
          maxIndexedOrSolutionsReached: false,
          maxIndexedAndSolutionsReached: false,
          maxScansToExplodeReached: false,
          prunedSimilarIndexes: false,
          winningPlan: {
            isCached: false,
            stage: "LIMIT",
            limitAmount: 12,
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
                    "[\"paid\", \"paid\"]"
                  ],
                  createdAt: [
                    "[MaxKey, MinKey]"
                  ]
                }
              }
            }
          },
          rejectedPlans: []
        }
      ]
    }
  },
  executionStats: {
    nReturned: 12,
    executionTimeMillis: 0,
    totalKeysExamined: 12,
    totalDocsExamined: 12,
    executionStages: {
      stage: "SINGLE_SHARD",
      nReturned: 12,
      executionTimeMillis: 0,
      totalKeysExamined: 12,
      totalDocsExamined: 12,
      totalChildMillis: NumberLong("0"),
      shards: [
        {
          shardName: "replSet-89a889c8-deed-4875-9845-fb53101f4d6b",
          executionSuccess: true,
          nReturned: 12,
          executionTimeMillis: 0,
          totalKeysExamined: 12,
          totalDocsExamined: 12,
          executionStages: {
            isCached: false,
            stage: "LIMIT",
            nReturned: 12,
            executionTimeMillisEstimate: 0,
            works: 13,
            advanced: 12,
            needTime: 0,
            needYield: 0,
            saveState: 0,
            restoreState: 0,
            isEOF: 1,
            limitAmount: 12,
            inputStage: {
              stage: "FETCH",
              nReturned: 12,
              executionTimeMillisEstimate: 0,
              works: 12,
              advanced: 12,
              needTime: 0,
              needYield: 0,
              saveState: 0,
              restoreState: 0,
              isEOF: 0,
              docsExamined: 12,
              alreadyHasObj: 0,
              inputStage: {
                stage: "IXSCAN",
                nReturned: 12,
                executionTimeMillisEstimate: 0,
                works: 12,
                advanced: 12,
                needTime: 0,
                needYield: 0,
                saveState: 0,
                restoreState: 0,
                isEOF: 0,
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
                keysExamined: 12,
                seeks: 1,
                dupsTested: 0,
                dupsDropped: 0
              }
            }
          }
        }
      ]
    }
  },
  queryShapeHash: "C8916EAFFAEB0DF34F8E255A6C89B9210A6B2AE2626D61BC3C39B6B2B472A6C9",
  serverInfo: {
    host: "localhost",
    port: 32747,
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
  command: {
    find: "orders",
    filter: {
      status: "paid"
    },
    sort: {
      createdAt: -1
    },
    limit: NumberLong("12"),
    maxTimeMS: 60000,
    comment: "bison:explain:a14935d7-023a-4fd2-9c86-6400c0ca7128",
    $db: "test_B260D0A1873749458F00",
    lsid: {
      id: UUID("f663875a-8737-4a27-b291-7991053b83e3")
    },
    $clusterTime: {
      clusterTime: Timestamp({ t: 1790618068, i: 35 }),
      signature: {
        hash: BinData(0, "AAAAAAAAAAAAAAAAAAAAAAAAAAA="),
        keyId: NumberLong("0")
      }
    }
  },
  ok: Double(1),
  $clusterTime: {
    clusterTime: Timestamp({ t: 1790618068, i: 35 }),
    signature: {
      hash: BinData(0, "AAAAAAAAAAAAAAAAAAAAAAAAAAA="),
      keyId: NumberLong("0")
    }
  },
  operationTime: Timestamp({ t: 1790618068, i: 35 })
}