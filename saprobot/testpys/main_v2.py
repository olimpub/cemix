import os
import shutil
import re
import time
from watchdog.observers import Observer
from database import DatabaseOperations
from filehandler import FileHandler

if __name__ == "__main__":
    source_dir = "K:/Teszt/"
    success_dir = "K:/Teszt/success/"
    failed_dir = "K:/Teszt/failed/"
    processed_files = set()
    event_handler = FileHandler(source_dir, success_dir, failed_dir, processed_files)
    observer = Observer()
    observer.schedule(event_handler, path=source_dir, recursive=False)
    observer.start()
    try:
        while True:
            pass
    except KeyboardInterrupt:
        observer.stop()
    observer.join()

