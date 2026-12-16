{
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
  splitPipeline: null,
  shards: {
    "replSet-89a889c8-deed-4875-9845-fb53101f4d6b": {
      host: "127.0.0.1:56449",
      explainVersion: "2",
      stages: [
        {
          $cursor: {
            queryPlanner: {
              namespace: "test_B260D0A1873749458F00.orders",
              parsedQuery: {},
              indexFilterSet: false,
              queryHash: "9C0DAAC6",
              planCacheShapeHash: "9C0DAAC6",
              planCacheKey: "F11307F6",
              optimizationTimeMillis: 0,
              maxIndexedOrSolutionsReached: false,
              maxIndexedAndSolutionsReached: false,
              maxScansToExplodeReached: false,
              prunedSimilarIndexes: false,
              winningPlan: {
                isCached: false,
                queryPlan: {
                  stage: "GROUP",
                  planNodeId: 3,
                  inputStage: {
                    stage: "COLLSCAN",
                    planNodeId: 1,
                    filter: {},
                    direction: "forward"
                  }
                },
                slotBasedPlan: {
                  slots: "$$RESULT=s8 env: {  }",
                  stages: "[3] project [s8 = newObj(\"_id\", s5, \"c\", s7)] \n[3] project [s7 = (convert ( s6, int32) ?: s6)] \n[3] group [s5] [s6 = count()] spillSlots[s4] mergingExprs[sum(s4)] \n[3] project [s5 = (s1 ?: null)] \n[1] scan s2 s3 none none none none none none lowPriority [s1 = createdAt] @\"4bc89701-06e6-45b6-8bdc-d87bfe105369\" true false "
                }
              },
              rejectedPlans: []
            },
            executionStats: {
              executionSuccess: true,
              nReturned: 1000,
              executionTimeMillis: 1,
              totalKeysExamined: 0,
              totalDocsExamined: 1000,
              executionStages: {
                stage: "project",
                planNodeId: 3,
                nReturned: 1000,
                executionTimeMillisEstimate: 0,
                opens: 1,
                closes: 1,
                saveState: 6,
                restoreState: 6,
                isEOF: 1,
                projections: {
                  "8": "newObj(\"_id\", s5, \"c\", s7) "
                },
                inputStage: {
                  stage: "project",
                  planNodeId: 3,
                  nReturned: 1000,
                  executionTimeMillisEstimate: 0,
                  opens: 1,
                  closes: 1,
                  saveState: 6,
                  restoreState: 6,
                  isEOF: 1,
                  projections: {
                    "7": "(convert ( s6, int32) ?: s6) "
                  },
                  inputStage: {
                    stage: "group",
                    planNodeId: 3,
                    nReturned: 1000,
                    executionTimeMillisEstimate: 0,
                    opens: 1,
                    closes: 1,
                    saveState: 6,
                    restoreState: 6,
                    isEOF: 1,
                    groupBySlots: [
                      NumberLong("5")
                    ],
                    expressions: {
                      "6": "count() ",
                      initExprs: {
                        "6": null
                      }
                    },
                    mergingExprs: {
                      "4": "sum(s4) "
                    },
                    usedDisk: false,
                    spills: 0,
                    spilledBytes: 0,
                    spilledRecords: 0,
                    spilledDataStorageSize: 0,
                    inputStage: {
                      stage: "project",
                      planNodeId: 3,
                      nReturned: 1000,
                      executionTimeMillisEstimate: 0,
                      opens: 1,
                      closes: 1,
                      saveState: 6,
                      restoreState: 6,
                      isEOF: 1,
                      projections: {
                        "5": "(s1 ?: null) "
                      },
                      inputStage: {
                        stage: "scan",
                        planNodeId: 1,
                        nReturned: 1000,
                        executionTimeMillisEstimate: 0,
                        opens: 1,
                        closes: 1,
                        saveState: 6,
                        restoreState: 6,
                        isEOF: 1,
                        numReads: 1000,
                        recordSlot: 2,
                        recordIdSlot: 3,
                        scanFieldNames: [
                          "createdAt"
                        ],
                        scanFieldSlots: [
                          NumberLong("1")
                        ]
                      }
                    }
                  }
                }
              }
            }
          },
          nReturned: NumberLong("1000"),
          executionTimeMillisEstimate: NumberLong("1")
        },
        {
          $sort: {
            sortKey: {
              c: -1
            }
          },
          totalDataSizeSortedBytesEstimate: NumberLong("253000"),
          usedDisk: false,
          spills: NumberLong("0"),
          spilledDataStorageSize: NumberLong("0"),
          nReturned: NumberLong("1000"),
          executionTimeMillisEstimate: NumberLong("1")
        }
      ]
    }
  },
  queryShapeHash: "5870927569BD1CDD1882C3C5818D9072D372EBFC95DFBA14D7EFF1A0C8554B4A",
  command: {
    aggregate: "orders",
    pipeline: [
      {
        $group: {
          _id: "$createdAt",
          c: {
            $sum: 1
          }
        }
      },
      {
        $sort: {
          c: -1
        }
      }
    ],
    cursor: {},
    allowDiskUse: false,
    maxTimeMS: NumberLong("60000")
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